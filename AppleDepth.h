// AppleDepth.h
//
// Monocular depth C++ TOP for TouchDesigner on Apple Silicon.
// Adapted from aaronmylespereira/AppleVisionMask-TouchDesigner (MIT).
//
// Structural changes from the original:
//   * VNGeneratePersonSegmentationRequest -> VNCoreMLRequest (Depth Anything V2)
//   * uint8 mask buffers -> float depth buffers (8-bit quantizes depth into
//     visible layers; this is the single most important change)
//   * Model is loaded asynchronously because first-run CoreML compilation
//     stalls for seconds and would otherwise hang node creation
//   * Extra Info CHOP channels carrying per-frame min/max so normalization
//     can be done downstream in a GLSL TOP rather than baked in here
//
// Everything else -- the IOSurface pixel buffer pool, the GCD serial queue,
// the sequence-numbered delay line, the dual color buffer output -- is the
// original design and is left intact, because it is correct.

#include "TOP_CPlusPlusBase.h"
#include <vector>
#include <deque>
#include <mutex>
#include <atomic>
#include <dispatch/dispatch.h>

#ifdef __OBJC__
#import <Vision/Vision.h>
#import <CoreML/CoreML.h>
#import <CoreVideo/CoreVideo.h>
#import <Foundation/Foundation.h>
#endif

class AppleDepth : public TD::TOP_CPlusPlusBase
{
public:
    AppleDepth(const TD::OP_NodeInfo* info, TD::TOP_Context* context);
    virtual ~AppleDepth();

    virtual void    getGeneralInfo(TD::TOP_GeneralInfo* ginfo,
                                   const TD::OP_Inputs* inputs,
                                   void* reserved1) override;
    virtual void    execute(TD::TOP_Output* output,
                            const TD::OP_Inputs* inputs,
                            void* reserved1) override;

    virtual void    setupParameters(TD::OP_ParameterManager* manager,
                                    void* reserved1) override;
    virtual void    pulsePressed(const char* name, void* reserved1) override;

    virtual int32_t getNumInfoCHOPChans(void* reserved1) override;
    virtual void    getInfoCHOPChan(int32_t index,
                                    TD::OP_InfoCHOPChan* chan,
                                    void* reserved1) override;

private:
    struct FrameData {
        uint32_t sequence = 0;
        std::vector<uint8_t> bgraData;
        size_t width = 0;
        size_t height = 0;
    };

    // Float, not uint8. This is the change that keeps the point cloud from
    // banding into discrete parallel planes.
    struct DepthData {
        uint32_t sequence = 0;
        std::vector<float> depth;
        size_t width = 0;
        size_t height = 0;
        float minVal = 0.0f;
        float maxVal = 1.0f;
    };

    void    runInference(CVPixelBufferRef inputBuffer, uint32_t sequence);
    void    ensurePool(size_t width, size_t height);
    void    loadModelAsync(const char* path, int computeUnits);

#ifdef __OBJC__
    VNCoreMLRequest*  depthRequest;
    VNCoreMLModel*    visionModel;
#else
    void*             depthRequest;
    void*             visionModel;
#endif

    TD::TOP_Context*    myContext;
    int32_t             myExecuteCount;

    dispatch_queue_t    processingQueue;
    dispatch_queue_t    modelLoadQueue;
    std::mutex          depthMutex;
    std::mutex          modelMutex;
    std::atomic<bool>   isProcessing{false};
    std::atomic<bool>   isModelReady{false};
    std::atomic<bool>   isModelLoading{false};

    std::deque<FrameData> pendingFrames;
    std::deque<DepthData> depthHistory;
    std::deque<FrameData> freeFrames;

    FrameData           currentFrame;
    DepthData           currentDepth;
    bool                hasOutput = false;

    uint32_t            nextSequence = 0;
    uint32_t            lastMeasuredLatency = 0;

    CVPixelBufferPoolRef inputPool = nullptr;
    size_t              inputPoolW = 0;
    size_t              inputPoolH = 0;

    uint32_t            frameCounter = 0;

    std::string         loadedModelPath;
    int                 loadedComputeUnits = -1;
};
