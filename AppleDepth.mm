// AppleDepth.mm
//
// Depth Anything V2 via CoreML, wrapped as a TouchDesigner C++ TOP.
// Adapted from aaronmylespereira/AppleVisionMask-TouchDesigner (MIT).
//
// The model (DepthAnythingV2SmallF16.mlpackage, Apache 2.0) is fetched by
// CMake at configure time if missing and bundled into the plugin's
// Resources; the Model parameter overrides it when set.

#include "AppleDepth.h"
#include <algorithm>
#include <cmath>
#include <string>
#include <dlfcn.h>

// Path to the model copied into the bundle's Resources by CMake. Located
// relative to this binary via dladdr because the plugin has no ObjC class
// to anchor +[NSBundle bundleForClass:].
static std::string bundledModelPath() {
    Dl_info info;
    if (!dladdr((void*)&bundledModelPath, &info) || !info.dli_fname) return "";
    NSString* binPath = [NSString stringWithUTF8String:info.dli_fname];
    // .../AppleDepth.plugin/Contents/MacOS/AppleDepth -> .../Contents/Resources
    NSString* resPath = [[[[binPath stringByDeletingLastPathComponent]
        stringByDeletingLastPathComponent]
        stringByAppendingPathComponent:@"Resources"]
        stringByAppendingPathComponent:@"DepthAnythingV2SmallF16.mlpackage"];
    if (![[NSFileManager defaultManager] fileExistsAtPath:resPath]) return "";
    return std::string([resPath UTF8String]);
}

extern "C" {

DLLEXPORT
void FillTOPPluginInfo(TD::TOP_PluginInfo* info) {
    info->apiVersion = TD::TOPCPlusPlusAPIVersion;
    info->executeMode = TD::TOP_ExecuteMode::CPUMem;

    info->customOPInfo.opType->setString("Appledepth");
    info->customOPInfo.opLabel->setString("Apple Depth");
    info->customOPInfo.opIcon->setString("ADP");
    info->customOPInfo.minInputs = 1;
    info->customOPInfo.maxInputs = 1;
}

DLLEXPORT
TD::TOP_CPlusPlusBase* CreateTOPInstance(const TD::OP_NodeInfo* info,
                                         TD::TOP_Context* context) {
    return new AppleDepth(info, context);
}

DLLEXPORT
void DestroyTOPInstance(TD::TOP_CPlusPlusBase* instance,
                        TD::TOP_Context* context) {
    delete (AppleDepth*)instance;
}

}  // extern "C"

// ---------------------------------------------------------------- lifecycle

AppleDepth::AppleDepth(const TD::OP_NodeInfo* info, TD::TOP_Context* context)
    : myContext(context), myExecuteCount(0) {
    depthRequest = nil;
    visionModel = nil;

    processingQueue = dispatch_queue_create("com.appledepth.processing",
                                            DISPATCH_QUEUE_SERIAL);
    modelLoadQueue = dispatch_queue_create("com.appledepth.modelload",
                                           DISPATCH_QUEUE_SERIAL);
}

AppleDepth::~AppleDepth() {
    // Drain both queues before tearing down -- the dispatch blocks capture
    // raw `this`, so they must not outlive the object.
    dispatch_sync(processingQueue, ^{});
    dispatch_sync(modelLoadQueue, ^{});

    if (inputPool) CVPixelBufferPoolRelease(inputPool);
}

void AppleDepth::getGeneralInfo(TD::TOP_GeneralInfo* ginfo,
                                const TD::OP_Inputs* inputs,
                                void* reserved1) {
    ginfo->cookEveryFrame = true;
}

// ---------------------------------------------------------------- model load
//
// CoreML compiles the model on first load, which can take several seconds.
// Doing that on the main thread hangs TouchDesigner while the node is being
// created, so it goes on its own queue and output is gated behind
// isModelReady.

void AppleDepth::loadModelAsync(const char* path, int computeUnits) {
    if (isModelLoading.load()) return;

    std::string pathCopy(path ? path : "");
    if (pathCopy.empty()) {
        // modelPath() returns "" when the .mlpackage is missing from
        // Resources. Every other failure below logs, so without this the
        // node would just sit at model_ready 0 with no explanation.
        NSLog(@"[AppleDepth] model not found in plugin bundle Resources");
        return;
    }

    isModelLoading.store(true);
    isModelReady.store(false);

    dispatch_async(modelLoadQueue, ^{
        @autoreleasepool {
            NSString* nsPath = [NSString stringWithUTF8String:pathCopy.c_str()];
            NSURL* url = [NSURL fileURLWithPath:nsPath];
            NSError* err = nil;

            // .mlpackage must be compiled to .mlmodelc before loading.
            // compileModelAtURL caches, so this is only slow the first time.
            NSURL* compiledURL = url;
            if ([nsPath hasSuffix:@".mlpackage"]) {
                compiledURL = [MLModel compileModelAtURL:url error:&err];
                if (err || !compiledURL) {
                    NSLog(@"[AppleDepth] compile failed: %@", err);
                    isModelLoading.store(false);
                    return;
                }
            }

            MLModelConfiguration* cfg = [[MLModelConfiguration alloc] init];
            switch (computeUnits) {
                case 0: cfg.computeUnits = MLComputeUnitsAll; break;
                case 1: cfg.computeUnits = MLComputeUnitsCPUAndGPU; break;
                case 2: cfg.computeUnits = MLComputeUnitsCPUAndNeuralEngine; break;
                default: cfg.computeUnits = MLComputeUnitsAll; break;
            }

            MLModel* mlModel = [MLModel modelWithContentsOfURL:compiledURL
                                                 configuration:cfg
                                                         error:&err];
            if (err || !mlModel) {
                NSLog(@"[AppleDepth] model load failed: %@", err);
                isModelLoading.store(false);
                return;
            }

            VNCoreMLModel* vnModel = [VNCoreMLModel modelForMLModel:mlModel
                                                              error:&err];
            if (err || !vnModel) {
                NSLog(@"[AppleDepth] VNCoreMLModel failed: %@", err);
                isModelLoading.store(false);
                return;
            }

            VNCoreMLRequest* req =
                [[VNCoreMLRequest alloc] initWithModel:vnModel];

            // ScaleFill stretches to the model's square input. CenterCrop
            // would throw away the edges of frame, which for a depth effect
            // means losing field of view -- almost never what you want.
            req.imageCropAndScaleOption = VNImageCropAndScaleOptionScaleFill;

            {
                std::lock_guard<std::mutex> lock(modelMutex);
                visionModel = vnModel;
                depthRequest = req;
            }

            isModelReady.store(true);
            isModelLoading.store(false);
            NSLog(@"[AppleDepth] model ready");
        }
    });
}

// ---------------------------------------------------------------- pool

void AppleDepth::ensurePool(size_t width, size_t height) {
    if (inputPool && inputPoolW == width && inputPoolH == height) return;

    if (inputPool) {
        CVPixelBufferPoolRelease(inputPool);
        inputPool = nullptr;
    }

    NSDictionary* poolAttrs =
        @{(NSString*)kCVPixelBufferPoolMinimumBufferCountKey : @3};
    NSDictionary* bufferAttrs = @{
        (NSString*)kCVPixelBufferWidthKey : @(width),
        (NSString*)kCVPixelBufferHeightKey : @(height),
        (NSString*)kCVPixelBufferPixelFormatTypeKey : @(kCVPixelFormatType_32BGRA),
        // IOSurface backing is what lets CoreML/ANE read this without a copy.
        (NSString*)kCVPixelBufferIOSurfacePropertiesKey : @{}
    };

    CVPixelBufferPoolCreate(kCFAllocatorDefault,
                            (__bridge CFDictionaryRef)poolAttrs,
                            (__bridge CFDictionaryRef)bufferAttrs, &inputPool);
    inputPoolW = width;
    inputPoolH = height;
}

// ---------------------------------------------------------------- inference
//
// Depth Anything CoreML exports differ in output type depending on who did the
// conversion: some emit an image (VNPixelBufferObservation), some emit an
// MLMultiArray (VNCoreMLFeatureValueObservation). Both are handled below --
// CHECK which one Apple's build actually returns and delete the other branch
// once you know.

void AppleDepth::runInference(CVPixelBufferRef inputBuffer, uint32_t sequence) {
    @autoreleasepool {
        VNCoreMLRequest* req = nil;
        {
            std::lock_guard<std::mutex> lock(modelMutex);
            req = depthRequest;
        }
        if (!req) {
            CVPixelBufferRelease(inputBuffer);
            isProcessing.store(false);
            return;
        }

        VNImageRequestHandler* handler =
            [[VNImageRequestHandler alloc] initWithCVPixelBuffer:inputBuffer
                                                        options:@{}];
        NSError* error = nil;
        [handler performRequests:@[req] error:&error];

        if (error || req.results.count == 0) {
            if (error) NSLog(@"[AppleDepth] inference error: %@", error);
            CVPixelBufferRelease(inputBuffer);
            isProcessing.store(false);
            return;
        }

        DepthData dd;
        dd.sequence = sequence;
        bool ok = false;

        id firstResult = req.results.firstObject;

        // --- Branch A: model outputs an image ---
        if ([firstResult isKindOfClass:[VNPixelBufferObservation class]]) {
            VNPixelBufferObservation* obs =
                (VNPixelBufferObservation*)firstResult;
            CVPixelBufferRef buf = obs.pixelBuffer;
            if (buf) {
                CVPixelBufferLockBaseAddress(buf, kCVPixelBufferLock_ReadOnly);

                size_t w = CVPixelBufferGetWidth(buf);
                size_t h = CVPixelBufferGetHeight(buf);
                size_t bpr = CVPixelBufferGetBytesPerRow(buf);
                OSType fmt = CVPixelBufferGetPixelFormatType(buf);
                uint8_t* base = (uint8_t*)CVPixelBufferGetBaseAddress(buf);

                dd.width = w;
                dd.height = h;
                dd.depth.resize(w * h);

                for (size_t y = 0; y < h; ++y) {
                    uint8_t* row = base + y * bpr;
                    float* dst = dd.depth.data() + y * w;
                    if (fmt == kCVPixelFormatType_OneComponent32Float) {
                        memcpy(dst, row, w * sizeof(float));
                    } else if (fmt == kCVPixelFormatType_OneComponent16Half) {
                        __fp16* src = (__fp16*)row;
                        for (size_t x = 0; x < w; ++x) dst[x] = (float)src[x];
                    } else {  // OneComponent8 -- lossy, but handle it
                        for (size_t x = 0; x < w; ++x)
                            dst[x] = (float)row[x] / 255.0f;
                    }
                }

                CVPixelBufferUnlockBaseAddress(buf, kCVPixelBufferLock_ReadOnly);
                ok = true;
            }
        }
        // --- Branch B: model outputs an MLMultiArray ---
        else if ([firstResult
                     isKindOfClass:[VNCoreMLFeatureValueObservation class]]) {
            VNCoreMLFeatureValueObservation* obs =
                (VNCoreMLFeatureValueObservation*)firstResult;
            MLMultiArray* arr = obs.featureValue.multiArrayValue;
            if (arr) {
                // Expected shape (1, H, W) or (1, 1, H, W); take the last two.
                NSInteger nd = arr.shape.count;
                size_t h = (nd >= 2) ? arr.shape[nd - 2].unsignedLongValue : 0;
                size_t w = (nd >= 1) ? arr.shape[nd - 1].unsignedLongValue : 0;

                if (w && h) {
                    dd.width = w;
                    dd.height = h;
                    dd.depth.resize(w * h);

                    // Strides are in elements, not bytes.
                    NSInteger sy = (nd >= 2)
                                       ? arr.strides[nd - 2].integerValue : 0;
                    NSInteger sx = (nd >= 1)
                                       ? arr.strides[nd - 1].integerValue : 1;
                    void* raw = arr.dataPointer;

                    if (arr.dataType == MLMultiArrayDataTypeFloat32) {
                        float* src = (float*)raw;
                        for (size_t y = 0; y < h; ++y)
                            for (size_t x = 0; x < w; ++x)
                                dd.depth[y * w + x] = src[y * sy + x * sx];
                    } else if (arr.dataType == MLMultiArrayDataTypeFloat16) {
                        __fp16* src = (__fp16*)raw;
                        for (size_t y = 0; y < h; ++y)
                            for (size_t x = 0; x < w; ++x)
                                dd.depth[y * w + x] =
                                    (float)src[y * sy + x * sx];
                    } else {  // Double
                        double* src = (double*)raw;
                        for (size_t y = 0; y < h; ++y)
                            for (size_t x = 0; x < w; ++x)
                                dd.depth[y * w + x] =
                                    (float)src[y * sy + x * sx];
                    }
                    ok = true;
                }
            }
        }

        if (ok) {
            // Measure the range here where we already have the data, and
            // publish it via Info CHOP. Normalization itself is deliberately
            // left to a GLSL TOP downstream so it stays visible and tunable.
            float lo = dd.depth[0], hi = dd.depth[0];
            for (float v : dd.depth) {
                lo = std::min(lo, v);
                hi = std::max(hi, v);
            }
            dd.minVal = lo;
            dd.maxVal = hi;

            std::lock_guard<std::mutex> lock(depthMutex);
            if (depthHistory.size() > 4) depthHistory.pop_front();
            depthHistory.push_back(std::move(dd));
        }

        CVPixelBufferRelease(inputBuffer);
        isProcessing.store(false);
    }
}

// ---------------------------------------------------------------- parameters

void AppleDepth::setupParameters(TD::OP_ParameterManager* manager,
                                 void* reserved1) {
    {
        TD::OP_StringParameter sp;
        sp.name = "Computeunits";
        sp.label = "Compute Units";
        sp.defaultValue = "All";
        const char* names[] = {"All", "Cpugpu", "Cpuane"};
        const char* labels[] = {"All (let CoreML choose)",
                                "CPU + GPU",
                                "CPU + Neural Engine"};
        manager->appendMenu(sp, 3, names, labels);
    }
    {
        TD::OP_NumericParameter np;
        np.name = "Syncframes";
        np.label = "Sync Delay (Frames)";
        np.defaultValues[0] = 3;
        np.minSliders[0] = 0;
        np.maxSliders[0] = 10;
        np.clampMins[0] = true;
        manager->appendInt(np);
    }
    {
        TD::OP_NumericParameter np;
        np.name = "Processinterval";
        np.label = "Process Every N Frames";
        np.defaultValues[0] = 1;
        np.minSliders[0] = 1;
        np.maxSliders[0] = 10;
        manager->appendInt(np);
    }
    {
        TD::OP_NumericParameter np;
        np.name = "Reload";
        np.label = "Reload Model";
        manager->appendPulse(np);
    }
}

void AppleDepth::pulsePressed(const char* name, void* reserved1) {
    if (strcmp(name, "Reload") == 0) {
        isModelReady.store(false);
        loadedModelPath.clear();
        loadedComputeUnits = -1;
    }
}

// ---------------------------------------------------------------- info chop

int32_t AppleDepth::getNumInfoCHOPChans(void* reserved1) { return 5; }

void AppleDepth::getInfoCHOPChan(int32_t index, TD::OP_InfoCHOPChan* chan,
                                 void* reserved1) {
    switch (index) {
        case 0:
            chan->name->setString("latency_frames");
            chan->value = (float)lastMeasuredLatency;
            break;
        case 1:
            chan->name->setString("queue_size");
            chan->value = (float)pendingFrames.size();
            break;
        case 2:
            chan->name->setString("model_ready");
            chan->value = isModelReady.load() ? 1.0f : 0.0f;
            break;
        // Feed these into a Lag CHOP and export to your GLSL TOP uniforms.
        // Smoothing the range over time is what stops the depth from lurching
        // whenever something enters or leaves frame.
        case 3:
            chan->name->setString("depth_min");
            chan->value = currentDepth.minVal;
            break;
        case 4:
            chan->name->setString("depth_max");
            chan->value = currentDepth.maxVal;
            break;
    }
}

// ---------------------------------------------------------------- execute

void AppleDepth::execute(TD::TOP_Output* output, const TD::OP_Inputs* inputs,
                         void* reserved1) {
    myExecuteCount++;

    int computeUnits = inputs->getParInt("Computeunits");
    int processInterval = std::max(1, (int)inputs->getParInt("Processinterval"));
    int syncDelay = std::max(0, (int)inputs->getParInt("Syncframes"));

    // Reload if the compute units changed. The model always comes from the
    // plugin bundle's Resources.
    std::string pathStr = bundledModelPath();
    if (!pathStr.empty() &&
        (pathStr != loadedModelPath || computeUnits != loadedComputeUnits)) {
        loadedModelPath = pathStr;
        loadedComputeUnits = computeUnits;
        loadModelAsync(pathStr.c_str(), computeUnits);
    }

    if (inputs->getNumInputs() <= 0) return;
    const TD::OP_TOPInput* input = inputs->getInputTOP(0);
    if (!input) return;

    // BGRA8 maps 1:1 onto kCVPixelFormatType_32BGRA, and TD does the vertical
    // flip on the GPU -- no CPU-side conversion needed at all.
    TD::OP_TOPInputDownloadOptions downloadOpts;
    downloadOpts.pixelFormat = TD::OP_PixelFormat::BGRA8Fixed;
    downloadOpts.verticalFlip = true;

    TD::OP_SmartRef<TD::OP_TOPDownloadResult> downloadResult =
        input->downloadTexture(downloadOpts, nullptr);
    if (!downloadResult) return;

    size_t width = downloadResult->textureDesc.width;
    size_t height = downloadResult->textureDesc.height;

    // Every frame enters the delay line, whether or not it gets inferred on.
    {
        FrameData fd;
        if (!freeFrames.empty()) {
            fd = std::move(freeFrames.front());
            freeFrames.pop_front();
        }
        fd.sequence = nextSequence++;
        fd.width = width;
        fd.height = height;
        fd.bgraData.assign((uint8_t*)downloadResult->getData(),
                           (uint8_t*)downloadResult->getData() +
                               width * height * 4);
        pendingFrames.push_back(std::move(fd));
    }

    // Submit for inference only if the worker is free -- drop, never queue.
    frameCounter++;
    if (isModelReady.load() && (frameCounter % processInterval == 0) &&
        !isProcessing.load()) {
        ensurePool(width, height);
        CVPixelBufferRef poolBuffer = nullptr;
        if (CVPixelBufferPoolCreatePixelBuffer(nullptr, inputPool,
                                              &poolBuffer) == kCVReturnSuccess &&
            poolBuffer) {
            CVPixelBufferLockBaseAddress(poolBuffer, 0);
            uint8_t* dst = (uint8_t*)CVPixelBufferGetBaseAddress(poolBuffer);
            size_t dstBPR = CVPixelBufferGetBytesPerRow(poolBuffer);
            uint8_t* src = (uint8_t*)downloadResult->getData();
            size_t srcBPR = width * 4;
            for (size_t y = 0; y < height; ++y)
                memcpy(dst + y * dstBPR, src + y * srcBPR, srcBPR);
            CVPixelBufferUnlockBaseAddress(poolBuffer, 0);

            isProcessing.store(true);
            uint32_t seq = pendingFrames.back().sequence;
            dispatch_async(processingQueue, ^{
                this->runInference(poolBuffer, seq);
            });
        }
    }

    // Pick up the newest completed result and measure how far behind it is.
    {
        std::lock_guard<std::mutex> lock(depthMutex);
        if (!depthHistory.empty()) {
            currentDepth = std::move(depthHistory.back());
            depthHistory.clear();
            lastMeasuredLatency = nextSequence - currentDepth.sequence;
            hasOutput = true;
        }
    }

    // Advance the delay line every frame so output stays at full rate.
    if (pendingFrames.size() > (size_t)syncDelay) {
        currentFrame = std::move(pendingFrames.front());
        pendingFrames.pop_front();
    } else {
        return;
    }

    if (!hasOutput) {
        freeFrames.push_back(std::move(currentFrame));
        return;
    }

    // --- OUTPUT 0: raw depth at native model resolution, 32-bit float ---
    //
    // Deliberately NOT upscaled here. Do that in a GLSL TOP with a joint
    // bilateral filter guided by output 1 -- sharper edges than bilinear and
    // it runs on the GPU instead of stalling this thread.
    {
        size_t outW = currentDepth.width;
        size_t outH = currentDepth.height;
        uint64_t outSize = outW * outH * sizeof(float);

        TD::OP_SmartRef<TD::TOP_Buffer> outBuffer =
            myContext->createOutputBuffer(outSize, TD::TOP_BufferFlags::None,
                                          nullptr);
        memcpy(outBuffer->data, currentDepth.depth.data(), outSize);

        TD::TOP_UploadInfo uploadInfo;
        uploadInfo.textureDesc.width = (uint32_t)outW;
        uploadInfo.textureDesc.height = (uint32_t)outH;
        uploadInfo.textureDesc.texDim = TD::OP_TexDim::e2D;
        uploadInfo.textureDesc.pixelFormat = TD::OP_PixelFormat::Mono32Float;
        uploadInfo.firstPixel = TD::TOP_FirstPixel::TopLeft;
        uploadInfo.colorBufferIndex = 0;
        output->uploadBuffer(&outBuffer, uploadInfo, nullptr);
    }

    // --- OUTPUT 1: original RGB, time-aligned to the depth above ---
    {
        uint64_t outSize = currentFrame.width * currentFrame.height * 4;
        TD::OP_SmartRef<TD::TOP_Buffer> outBuffer =
            myContext->createOutputBuffer(outSize, TD::TOP_BufferFlags::None,
                                          nullptr);
        memcpy(outBuffer->data, currentFrame.bgraData.data(), outSize);

        TD::TOP_UploadInfo uploadInfo;
        uploadInfo.textureDesc.width = (uint32_t)currentFrame.width;
        uploadInfo.textureDesc.height = (uint32_t)currentFrame.height;
        uploadInfo.textureDesc.texDim = TD::OP_TexDim::e2D;
        uploadInfo.textureDesc.pixelFormat = TD::OP_PixelFormat::BGRA8Fixed;
        uploadInfo.firstPixel = TD::TOP_FirstPixel::TopLeft;
        uploadInfo.colorBufferIndex = 1;
        output->uploadBuffer(&outBuffer, uploadInfo, nullptr);
    }

    freeFrames.push_back(std::move(currentFrame));
}
