#import <Cocoa/Cocoa.h>
#import <Metal/Metal.h>
#import <MetalKit/MetalKit.h>
#import <AVFoundation/AVFoundation.h>
#import <ScreenCaptureKit/ScreenCaptureKit.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#import "../Source/Renderer.hpp"
#import "../Source/Sim.hpp"
#import "../Source/LaunchPrompt.hpp"
#import "../Source/MusicAnalysis.hpp"
#import "../Source/InstrumentAnalysis.hpp"
#include "../Source/ChoreographyTiming.hpp"
#include <mach/mach_time.h>
#include <algorithm>
#include <cmath>
#include <cstdio>
#include <signal.h>
#include <mutex>
#include <deque>
#include <vector>

static dispatch_queue_t musicAnalysisQueue(void) {
  static dispatch_queue_t queue;
  static dispatch_once_t onceToken;
  dispatch_once(&onceToken, ^{
    queue = dispatch_queue_create("nbody.music-analysis", DISPATCH_QUEUE_SERIAL);
  });
  return queue;
}

@interface OrbitView : MTKView
@property(nonatomic) float cameraYaw;
@property(nonatomic) float cameraPitch;
@property(nonatomic) float cameraDistance;
@property(nonatomic) float cameraPanX;
@property(nonatomic) float cameraPanY;
@property(nonatomic) BOOL cameraPathActive;
@property(nonatomic) CFAbsoluteTime cameraPathStartTime;
@property(nonatomic) float cameraPathYawOrigin;
@property(nonatomic) float cameraPathPitchOrigin;
@property(nonatomic) float cameraPathDistanceOrigin;
- (void)resetCamera;
- (void)startCameraPath;
- (void)updateCameraPath;
@end

@implementation OrbitView
- (instancetype)initWithFrame:(NSRect)frame device:(id<MTLDevice>)device {
  if ((self = [super initWithFrame:frame device:device])) [self resetCamera];
  return self;
}
- (BOOL)acceptsFirstResponder { return YES; }
- (BOOL)acceptsFirstMouse:(NSEvent *)event { return YES; }
- (void)resetCamera {
  self.cameraPathActive = NO;
  self.cameraYaw = 0.35f;
  // Show the depth and crossings of the selected starting shape.
  self.cameraPitch = 0.42f;
  self.cameraDistance = 5.8f;
  self.cameraPanX = 0.0f;
  self.cameraPanY = 0.0f;
}
- (void)mouseDown:(NSEvent *)event {
  [self.window makeFirstResponder:self];
  if (event.clickCount == 2) [self resetCamera];
}
- (void)rightMouseDown:(NSEvent *)event {
  [self.window makeFirstResponder:self];
  self.cameraPathActive = NO;
}
- (void)rightMouseDragged:(NSEvent *)event {
  self.cameraPathActive = NO;
  const float height = (float)std::max(1.0, self.bounds.size.height);
  const float aspect = (float)(self.bounds.size.width / height);
  const float scaleY = self.cameraDistance / (height * 1.035f);
  self.cameraPanX -= (float)event.deltaX * scaleY * aspect;
  self.cameraPanY += (float)event.deltaY * scaleY;
}
- (void)mouseDragged:(NSEvent *)event {
  self.cameraPathActive = NO;
  self.cameraYaw = std::remainder(self.cameraYaw + (float)event.deltaX * 0.008f, 6.2831853f);
  self.cameraPitch = std::clamp(self.cameraPitch + (float)event.deltaY * 0.008f, -1.48f, 1.48f);
}
- (void)scrollWheel:(NSEvent *)event {
  self.cameraPathActive = NO;
  self.cameraDistance = std::clamp(self.cameraDistance * std::exp((float)event.scrollingDeltaY * 0.02f), 0.15f, 12.0f);
}
- (void)startCameraPath {
  [self resetCamera];
  self.cameraPathYawOrigin = self.cameraYaw;
  self.cameraPathPitchOrigin = self.cameraPitch;
  self.cameraPathDistanceOrigin = self.cameraDistance;
  self.cameraPathStartTime = CFAbsoluteTimeGetCurrent();
  self.cameraPathActive = YES;
}
- (void)updateCameraPath {
  if (!self.cameraPathActive) return;
  const double phase = 6.28318530718 * (CFAbsoluteTimeGetCurrent() - self.cameraPathStartTime) / 36.0;
  // Relative offsets are zero at phase zero and repeat without a jump.
  self.cameraYaw = self.cameraPathYawOrigin
      + (float)(phase + 0.24 * sin(phase) + 0.10 * sin(2.0 * phase));
  self.cameraPitch = self.cameraPathPitchOrigin
      + 0.25f * (float)(sin(phase + 0.3) - sin(0.3))
      + 0.09f * (float)(sin(2.0 * phase - 0.8) - sin(-0.8));
  self.cameraDistance = self.cameraPathDistanceOrigin
      + 0.8f * (2.0f * (float)(sin(phase + 0.7) - sin(0.7))
      + 0.35f * (float)(sin(2.0 * phase - 0.4) - sin(-0.4)));
}
- (void)keyDown:(NSEvent *)event {
  if ([event.charactersIgnoringModifiers.lowercaseString isEqualToString:@"c"]) [self resetCamera];
  else [super keyDown:event];
}
@end

struct PresentationStats {
  std::mutex lock;
  std::deque<double> recent;
  uint64_t count = 0;
  double last = 0;
  uint64_t renderCompleted = 0;
  double renderGPU = 0;
  struct Snapshot { uint64_t count, renderCompleted; double last, renderGPU; };
  Snapshot snapshot() {
    std::lock_guard guard(lock);
    return {count, renderCompleted, last, renderGPU};
  }
  void recordGPU(id<MTLCommandBuffer> cb) {
    if (cb.status != MTLCommandBufferStatusCompleted) return;
    std::lock_guard guard(lock);
    ++renderCompleted;
    renderGPU += 1000*(cb.GPUEndTime-cb.GPUStartTime);
  }
  void record(double time) {
    std::lock_guard guard(lock);
    if (time <= last) return;
    last = time;
    ++count;
    recent.push_back(time);
    while (recent.size() > 1 && recent.front() < time - 1.0) recent.pop_front();
  }
  double fps() {
    std::lock_guard guard(lock);
    return recent.size() > 1 ? (recent.size()-1)/(recent.back()-recent.front()) : 0;
  }
};

@interface ViewDelegate : NSObject<MTKViewDelegate, SCStreamOutput, SCStreamDelegate> {
  std::shared_ptr<PresentationStats> _presentations;
  CFAbsoluteTime _nextDiagnostics;
  bool _treeReady;
  float _minAudioGravity, _maxAudioGravity;
  uint32_t _audioStepCount;
  CFAbsoluteTime _trackStartTime;
  int _activeCueIndex;
  std::vector<MusicFrame> _musicFrames;
  std::vector<MusicExpressionFrame> _leadExpression;
  MusicFrame _visualMusic;
  double _previousAudioTime;
  double _previousPhysicsTime;
  double _musicFrameDuration;
  NSUInteger _analysisGeneration;
}
@property(nonatomic,strong) id<MTLDevice> dev;
@property(nonatomic,strong) id<MTLRenderPipelineState> pipe;
@property(nonatomic,strong) id<MTLRenderPipelineState> debugPipe;
@property(nonatomic,strong) NSTextField *diagnosticsLabel;
@property(nonatomic) BOOL benchmarkPlayback;
@property(nonatomic,strong) id<MTLDepthStencilState> depthState;
@property(nonatomic,strong) AVAudioEngine *audioEngine;
@property(nonatomic,strong) AVAudioPlayerNode *player;
@property(nonatomic,strong) AVAudioFile *audioFile;
@property(nonatomic,strong) AVAudioFile *playbackFile;
@property(nonatomic,strong) NSURL *preparedSampleURL;
@property(nonatomic,strong) SCStream *captureStream;
@property(nonatomic,strong) AVAssetWriter *recordingWriter;
@property(nonatomic,strong) AVAssetWriterInput *recordingVideoInput;
@property(nonatomic,strong) AVAssetWriterInput *recordingAudioInput;
@property(nonatomic,strong) dispatch_queue_t recordingQueue;
@property(nonatomic) BOOL recordingSessionStarted;
@property(nonatomic) BOOL recordingWriterStartAttempted;
@property(nonatomic) BOOL recordingStopInProgress;
@property(nonatomic,strong) NSMutableArray *recordingStopCompletions;
@property(nonatomic,weak) MTKView *view;
@property(nonatomic,strong) NSBox *loadingPanel;
@property(nonatomic,strong) NSProgressIndicator *loadingBar;
@property(nonatomic) Renderer* sim;
@property(nonatomic) uint32_t N;
@property(nonatomic) float pointSizeScale;
@property(nonatomic) float simulationSpeed;
@property(nonatomic) float gravityScale;
@property(nonatomic) StartingShape startingShape;
@property(nonatomic) BOOL paused;
- (void)togglePause;
- (void)restart;
- (void)loadAudioURL:(NSURL *)url;
- (BOOL)startPlayback;
- (void)stopAudio;
- (void)recordTrackToURL:(NSURL *)url;
- (void)stopRecording;
- (void)stopRecordingWithCompletion:(dispatch_block_t)completion;
- (BOOL)isRecording;
@end

@implementation ViewDelegate
- (instancetype)initWithView:(MTKView*)view particleCount:(uint32_t)particleCount particleSizeScale:(float)particleSizeScale simulationSpeed:(float)simulationSpeed gravityScale:(float)gravityScale startingShape:(StartingShape)startingShape force:(ForceConfig)force {
  if ((self=[super init])) {
    self.view = view;
    self.paused = YES;
    _minAudioGravity = INFINITY;
    _trackStartTime = 0.0;
    _activeCueIndex = -1;
    _analysisGeneration = 0;
    _visualMusic = {};
    _previousAudioTime = -1.0;
  _previousPhysicsTime = -1.0;
    _musicFrameDuration = 0.04;
    _recordingQueue = dispatch_queue_create("music.choreography.recording", DISPATCH_QUEUE_SERIAL);
    _recordingStopCompletions = [NSMutableArray array];
    _dev = view.device;
    NSURL* cwd = [NSURL fileURLWithPath:[[NSFileManager defaultManager] currentDirectoryPath]];
    NSURL* nbodyLib = [cwd URLByAppendingPathComponent:@"Shaders/nbody.metallib"];
    NSURL* pointsLib = [cwd URLByAppendingPathComponent:@"Shaders/points.metallib"];

    _N = particleCount;
    _pointSizeScale = particleSizeScale;
    _simulationSpeed = simulationSpeed;
    _gravityScale = gravityScale;
    _startingShape = startingShape;
    _sim = new Renderer(_dev, nbodyLib, _N, force);
    if (force.diagnostics) {
      _presentations = std::make_shared<PresentationStats>();
      self.diagnosticsLabel = [NSTextField labelWithString:@""];
      self.diagnosticsLabel.font = [NSFont monospacedSystemFontOfSize:11 weight:NSFontWeightRegular];
      self.diagnosticsLabel.textColor = [NSColor colorWithWhite:.8 alpha:1];
      self.diagnosticsLabel.frame = NSMakeRect(12, 10, 920, 20);
      [view addSubview:self.diagnosticsLabel];
    }

    SimInit init = makeInit(_N, 42, self.startingShape);
    _sim->uploadInitialData(init.posXYZW.data(), init.velXYZW.data(), init.mass.data());

    NSError* err=nil;
    id<MTLLibrary> lib = [_dev newLibraryWithURL:pointsLib error:&err];
    if (!lib) { NSLog(@"points.metallib load failed: %@", err); abort(); }
    id<MTLFunction> vs = [lib newFunctionWithName:@"vs_points"];
    id<MTLFunction> fs = [lib newFunctionWithName:@"fs_solid"];
    MTLRenderPipelineDescriptor* d = [MTLRenderPipelineDescriptor new];
    d.vertexFunction = vs; d.fragmentFunction = fs;
    d.colorAttachments[0].pixelFormat = view.colorPixelFormat;
    d.colorAttachments[0].blendingEnabled = YES;
    d.colorAttachments[0].sourceRGBBlendFactor = MTLBlendFactorSourceAlpha;
    d.colorAttachments[0].destinationRGBBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
    d.colorAttachments[0].sourceAlphaBlendFactor = MTLBlendFactorOne;
    d.colorAttachments[0].destinationAlphaBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
    d.depthAttachmentPixelFormat = view.depthStencilPixelFormat;
    MTLDepthStencilDescriptor *depth = [MTLDepthStencilDescriptor new];
    depth.depthCompareFunction = MTLCompareFunctionLessEqual;
    depth.depthWriteEnabled = YES;
    _depthState = [_dev newDepthStencilStateWithDescriptor:depth];
    NSError* e=nil;
    _pipe = [_dev newRenderPipelineStateWithDescriptor:d error:&e];
    if (!_pipe) { NSLog(@"Failed to create render PSO: %@", e); abort(); }
    if (force.showTree && _sim->treeBuffer()) {
      d.vertexFunction = [lib newFunctionWithName:@"vs_tree"];
      d.fragmentFunction = [lib newFunctionWithName:@"fs_tree"];
      self.debugPipe = [_dev newRenderPipelineStateWithDescriptor:d error:&e];
      if (!self.debugPipe) NSLog(@"Failed to create tree overlay pipeline: %@", e);
    }
  }
  return self;
}

- (void)dealloc {
  delete _sim;
}

- (void)mtkView:(MTKView*)view drawableSizeWillChange:(CGSize)size {}
- (void)drawInMTKView:(MTKView*)view {
  if (_sim->integrationRejected() && !self.paused) {
    self.paused = YES;
    [self.player pause];
    self.view.window.title = @"Physics paused · out-of-range state · press R to restart";
  }
  AVAudioTime *playerTime = [self.player lastRenderTime];
  AVAudioTime *playerTimeInNode = playerTime ? [self.player playerTimeForNodeTime:playerTime] : nil;
  double trackTime = -1.0;
  if (playerTimeInNode && playerTimeInNode.isSampleTimeValid) {
    // Render timestamps describe the last audio quantum, not this video frame.
    // Advance to the current host clock, then account for the output path.
    const double elapsed = !self.paused && playerTime.isHostTimeValid
        ? std::clamp([AVAudioTime secondsForHostTime:mach_absolute_time()]
                     - [AVAudioTime secondsForHostTime:playerTime.hostTime], 0.0, 0.1)
        : 0.0;
    trackTime = (double)playerTimeInNode.sampleTime / playerTimeInNode.sampleRate
        + elapsed - self.audioEngine.outputNode.presentationLatency;
    if (self.paused && _previousAudioTime >= 0) trackTime = _previousAudioTime;
  }
  float leadStrength = 0;
  if (trackTime >= 0.0 && !_musicFrames.empty()) {
    const double position = std::max(0.0, trackTime) / _musicFrameDuration;
    const size_t index = std::min((size_t)position, _musicFrames.size() - 1);
    const size_t next = std::min(index + 1, _musicFrames.size() - 1);
    const float fraction = (float)(position - std::floor(position));
    const MusicFrame& a = _musicFrames[index];
    const MusicFrame& b = _musicFrames[next];
    if (_leadExpression.size() == _musicFrames.size())
      for (size_t part = 0; part < 6; ++part)
        leadStrength += _leadExpression[index][part]
            + (_leadExpression[next][part] - _leadExpression[index][part]) * fraction;
    // Prepared envelopes are centered on their original audio timestamps.
    // Interpolation provides continuous movement without an extra runtime lag.
    for (auto field : {&MusicFrame::energy, &MusicFrame::attack, &MusicFrame::brightness,
                       &MusicFrame::bass, &MusicFrame::mid, &MusicFrame::treble,
                       &MusicFrame::beat, &MusicFrame::phrase,
                       &MusicFrame::vocals, &MusicFrame::drums, &MusicFrame::instrumentBass,
                       &MusicFrame::guitar, &MusicFrame::piano, &MusicFrame::other})
      _visualMusic.*field = a.*field + (b.*field - a.*field) * fraction;
    _previousAudioTime = trackTime;
    const double physicsDelta = _previousPhysicsTime < 0.0 ? 1.0/60.0 : trackTime - _previousPhysicsTime;
    const float dt = (float)std::clamp(physicsDelta * 0.48 * self.simulationSpeed, 0.0, 0.02);
    const float musicGravity = (0.95f + 0.12f * _visualMusic.energy + 0.12f * _visualMusic.instrumentBass) * self.gravityScale;
    if (!self.paused && dt > 0 && _sim->step(dt, false, musicGravity,
        1.0f + 0.90f * std::clamp(leadStrength, 0.0f, 1.0f)) >= 0) {
      _previousPhysicsTime = trackTime;
      _treeReady = true;
      if (self.benchmarkPlayback) {
        ++_audioStepCount;
        _minAudioGravity = std::min(_minAudioGravity, musicGravity);
        _maxAudioGravity = std::max(_maxAudioGravity, musicGravity);
      }
    }
  }

  if (!self.audioFile && !self.paused &&
      _sim->step(std::min(0.02f, self.simulationSpeed * 0.008f), false, self.gravityScale) >= 0)
    _treeReady = true;

  if (_presentations && CFAbsoluteTimeGetCurrent() >= _nextDiagnostics) {
    _nextDiagnostics = CFAbsoluteTimeGetCurrent() + .25;
    StepTiming stats;
    const auto config = _sim->config();
    _sim->completedTiming(stats);
    NSString *setting = config.mode == ForceMode::Sampled ? [NSString stringWithFormat:@"%u sources", std::min(config.samples, _N)]
        : (_sim->treeBuffer() ? [NSString stringWithFormat:@"θ %.2f · leaf %u", config.theta, config.leaf] : @"all pairs");
    NSString *phase = _sim->treeBuffer() && stats.completed && !self.paused ?
        [NSString stringWithFormat:@" · tree %.2f ms · force %.2f ms", stats.cpuTree + stats.gpuTree, stats.force] : @"";
    NSString *latency = self.paused ? @"Paused" :
        (stats.completed ? [NSString stringWithFormat:@"%.2f ms/step", stats.total] : @"Waiting for physics");
    self.diagnosticsLabel.stringValue = [NSString stringWithFormat:@"%s · %u · %@ · %@ · %.1f FPS%@",
        forceName(config.mode), _N, setting, latency, _presentations->fps(), phase];
  }

  id<CAMetalDrawable> drawable = view.currentDrawable;
  MTLRenderPassDescriptor* rpd = view.currentRenderPassDescriptor;
  if (!drawable || !rpd) return;

  id<MTLCommandBuffer> cb = [_sim->commandQueue() commandBuffer];
  id<MTLRenderCommandEncoder> enc = [cb renderCommandEncoderWithDescriptor:rpd];
  [enc setRenderPipelineState:_pipe];
  [enc setDepthStencilState:_depthState];
  [enc setVertexBuffer:_sim->positionBuffer() offset:0 atIndex:0];
  OrbitView *orbit = (OrbitView *)view;
  [orbit updateCameraPath];
  float visualParameters[8] = {
      (float)(view.drawableSize.width / std::max(1.0, (double)view.drawableSize.height)),
      orbit.cameraYaw, orbit.cameraPitch, orbit.cameraDistance,
      orbit.cameraPanX, orbit.cameraPanY, 0, 0};
  [enc setVertexBytes:visualParameters length:sizeof(visualParameters) atIndex:1];
  float particleSize = self.pointSizeScale;
  [enc setVertexBytes:&particleSize length:sizeof(particleSize) atIndex:11];
  [enc drawPrimitives:MTLPrimitiveTypePoint vertexStart:0 vertexCount:_N];
  if (_treeReady && self.debugPipe) {
    [enc setRenderPipelineState:self.debugPipe];
    [enc setVertexBuffer:_sim->treeBuffer() offset:0 atIndex:0];
    [enc drawPrimitives:MTLPrimitiveTypeLine vertexStart:0 vertexCount:24 instanceCount:9];
  }
  [enc endEncoding];
  if (_presentations) {
    auto presentations = _presentations;
    if (self.benchmarkPlayback)
      [cb addCompletedHandler:^(id<MTLCommandBuffer> completed) { presentations->recordGPU(completed); }];
    [drawable addPresentedHandler:^(id<MTLDrawable> frame) {
      presentations->record(frame.presentedTime);
    }];
  }
  [cb presentDrawable:drawable];
  [cb commit];
}

- (void)togglePause {
  if (_sim->integrationRejected() || (self.audioFile && _musicFrames.empty())) return;
  self.paused = !self.paused;
  if (self.paused) [self.player pause];
  else if (self.player) {
    NSError *error = nil;
    if (![self.player playAndReturnError:&error]) NSLog(@"Could not resume audio: %@", error);
  }
  else if (self.playbackFile) [self startPlayback];
}
- (void)restart {
  if (self.loadingPanel && !self.loadingPanel.hidden) return;
  const bool failed = _sim->integrationRejected();
  SimInit init = makeInit(_N, 42, self.startingShape);
  _sim->uploadInitialData(init.posXYZW.data(), init.velXYZW.data(), init.mass.data());
  _treeReady = false;
  if (failed) self.view.window.title = @"Barnes-Hut · press Space to resume";
  _visualMusic = {};
  _previousAudioTime = -1.0;
  _previousPhysicsTime = -1.0;
  [self stopAudio];
  if (self.audioFile) {
    NSError *error = nil;
    self.playbackFile = [[AVAudioFile alloc] initForReading:self.preparedSampleURL ?: self.audioFile.url error:&error];
    if (!self.playbackFile) NSLog(@"Could not restart audio: %@", error);
  }
  self.paused = YES;
}

- (void)showMusicLoading {
  if (!self.loadingPanel) {
    NSBox *panel = [NSBox new];
    panel.boxType = NSBoxCustom;
    panel.fillColor = [NSColor colorWithWhite:0.09 alpha:0.97];
    panel.borderColor = [NSColor colorWithWhite:0.35 alpha:1.0];
    panel.cornerRadius = 12;
    panel.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:panel];
    [NSLayoutConstraint activateConstraints:@[
      [panel.centerXAnchor constraintEqualToAnchor:self.view.centerXAnchor],
      [panel.centerYAnchor constraintEqualToAnchor:self.view.centerYAnchor],
      [panel.widthAnchor constraintEqualToConstant:480],
      [panel.heightAnchor constraintEqualToConstant:170]
    ]];
    NSTextField *heading = [NSTextField labelWithString:@"Preparing your music"];
    heading.font = [NSFont boldSystemFontOfSize:18];
    heading.textColor = NSColor.whiteColor;
    heading.frame = NSMakeRect(24, 120, 432, 26);
    [panel.contentView addSubview:heading];
    NSTextField *status = [NSTextField wrappingLabelWithString:@"Separating the full track into instruments. The first preparation can take several minutes; cached tracks load faster."];
    status.font = [NSFont systemFontOfSize:12];
    status.textColor = NSColor.lightGrayColor;
    status.frame = NSMakeRect(24, 74, 432, 38);
    [panel.contentView addSubview:status];
    self.loadingBar = [[NSProgressIndicator alloc] initWithFrame:NSMakeRect(24, 49, 432, 12)];
    self.loadingBar.style = NSProgressIndicatorStyleBar;
    self.loadingBar.indeterminate = YES;
    self.loadingBar.usesThreadedAnimation = YES;
    [panel.contentView addSubview:self.loadingBar];
    NSTextField *hint = [NSTextField wrappingLabelWithString:@"When this panel disappears, press Space to play."];
    hint.font = [NSFont systemFontOfSize:12];
    hint.textColor = NSColor.whiteColor;
    hint.frame = NSMakeRect(24, 17, 432, 22);
    [panel.contentView addSubview:hint];
    self.loadingPanel = panel;
  }
  self.loadingPanel.hidden = NO;
  [self.loadingBar startAnimation:nil];
}
- (void)hideMusicLoading {
  [self.loadingBar stopAnimation:nil];
  self.loadingPanel.hidden = YES;
}

- (void)loadAudioURL:(NSURL *)url {
  if (_sim->config().controlled) return;
  NSError *error = nil;
  AVAudioFile *input = [[AVAudioFile alloc] initForReading:url error:&error];
  if (!input) {
    NSLog(@"Could not open audio file %@: %@", url, error);
    return;
  }

  [self hideMusicLoading];
  [self stopAudio];
  self.paused = YES;
  self.audioFile = input;
  self.preparedSampleURL = nil;
  NSUInteger generation = _analysisGeneration;
  _musicFrames.clear();
  _leadExpression.clear();
  _visualMusic = {};
  _previousAudioTime = -1.0;
  _previousPhysicsTime = -1.0;
  _activeCueIndex = -1;
  SimInit init = makeInit(_N, 42, self.startingShape);
  _sim->uploadInitialData(init.posXYZW.data(), init.velXYZW.data(), init.mass.data());
  _treeReady = false;

  [self showMusicLoading];
  self.view.window.title = [NSString stringWithFormat:@"Preparing track-fit choreography — %@", url.lastPathComponent];
  __weak ViewDelegate *weakSelf = self;
  dispatch_async(musicAnalysisQueue(), ^{
    @autoreleasepool {
      auto analysis = analyzeInstruments(url);
      auto leadExpression = prepareLeadExpression(analysis);
      if (!analysis.error) prepareChoreographyFrames(analysis);
      dispatch_async(dispatch_get_main_queue(), ^{
        ViewDelegate *owner = weakSelf;
        if (owner && generation == owner->_analysisGeneration) {
          [owner hideMusicLoading];
          if (analysis.error || analysis.frames.empty()) {
            owner.view.window.title = @"Audio analysis failed — choose another track";
            NSLog(@"Music analysis failed: %@", analysis.error);
            NSAlert *alert = [NSAlert new];
            alert.messageText = @"Could not prepare instruments";
            alert.informativeText = analysis.error ?: @"No audio could be analysed.";
            if (owner.view.window) [alert beginSheetModalForWindow:owner.view.window completionHandler:nil];
          } else {
            NSError *sampleError = nil;
            owner.playbackFile = [[AVAudioFile alloc] initForReading:analysis.sampleURL error:&sampleError];
            if (!owner.playbackFile) {
              owner.view.window.title = @"Could not open prepared audio";
              NSLog(@"Could not open prepared track: %@", sampleError);
              return;
            }
            owner.preparedSampleURL = analysis.sampleURL;
            owner->_musicFrames = analysis.frames;
            owner->_leadExpression = std::move(leadExpression);
            owner->_musicFrameDuration = analysis.frameDuration;
            owner.view.window.title = [NSString stringWithFormat:@"Ready — press Space — %@", url.lastPathComponent];
            if (owner.benchmarkPlayback) [owner togglePause];
          }
        }
      });
    }
  });
}

// Benchmark the same viewer, drawables and audio-clock updates used interactively.
- (void)measurePlayback {
  dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 2*NSEC_PER_SEC), dispatch_get_main_queue(), ^{
    const auto first = self->_presentations->snapshot();
    StepTiming stepFirst;
    self->_sim->completedTiming(stepFirst);
    const double start = CACurrentMediaTime();
    self->_minAudioGravity = INFINITY;
    self->_maxAudioGravity = 0;
    self->_audioStepCount = 0;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 6*NSEC_PER_SEC), dispatch_get_main_queue(), ^{
      const auto last = self->_presentations->snapshot();
      StepTiming stepLast;
      self->_sim->completedTiming(stepLast);
      const double seconds = CACurrentMediaTime() - start;
      const auto size = self.view.drawableSize;
      const auto rendered = last.count-first.count;
      const auto gpuFrames = last.renderCompleted-first.renderCompleted;
      printf("VISUAL,%u,%u,%u,%.0f,%.0f,%.6f,%llu,%.6f,%llu,%.6f,%.6f,%u,%.6f,%.6f\n",
          uint32_t(self->_sim->config().mode), self.N, uint32_t(self.startingShape),
          size.width, size.height, seconds, (unsigned long long)rendered,
          last.last > first.last && first.last > 0 ? rendered/(last.last-first.last) : 0,
          (unsigned long long)(stepLast.completed-stepFirst.completed),
          (stepLast.completed-stepFirst.completed)/seconds,
          gpuFrames ? (last.renderGPU-first.renderGPU)/gpuFrames : 0,
          self->_audioStepCount, self->_minAudioGravity, self->_maxAudioGravity);
      fflush(stdout);
      [NSApp terminate:nil];
    });
  });
}

- (BOOL)startPlayback {
  if (!self.audioFile || !self.playbackFile) return NO;
  NSError *error = nil;
  self.audioEngine = [AVAudioEngine new];
  self.player = [AVAudioPlayerNode new];
  [self.audioEngine attachNode:self.player];
  if (![self.audioEngine connect:self.player to:self.audioEngine.mainMixerNode format:self.audioFile.processingFormat error:&error]) {
    NSLog(@"Could not connect audio player: %@", error);
    return NO;
  }
  [self.audioEngine prepare];
  if (![self.audioEngine startAndReturnError:&error]) {
    NSLog(@"Could not start audio engine: %@", error);
    return NO;
  }
  __weak ViewDelegate *weakSelf = self;
  AVAudioPlayerNode *scheduledPlayer = self.player;
  [self.player scheduleFile:self.playbackFile atTime:nil
      completionCallbackType:AVAudioPlayerNodeCompletionDataPlayedBack
      completionHandler:^(AVAudioPlayerNodeCompletionCallbackType callbackType) {
    dispatch_async(dispatch_get_main_queue(), ^{
      ViewDelegate *owner = weakSelf;
      if (!owner || owner.player != scheduledPlayer) return;
      owner.paused = YES;
      [owner stopRecording];
    });
  }];
  if (![self.player playAndReturnError:&error]) {
    NSLog(@"Could not play audio file: %@", error);
    return NO;
  }
  if (self.benchmarkPlayback) [self measurePlayback];
  return YES;
}

- (void)recordTrackToURL:(NSURL *)url {
  if (!self.audioFile || _musicFrames.empty() || self.captureStream) return;
  [SCShareableContent getShareableContentExcludingDesktopWindows:YES onScreenWindowsOnly:YES
      completionHandler:^(SCShareableContent *content, NSError *error) {
    if (error || !content) {
      NSLog(@"Could not access window capture: %@", error);
      return;
    }
    SCWindow *target = nil;
    for (SCWindow *candidate in content.windows) {
      if (candidate.windowID == (CGWindowID)NSApp.keyWindow.windowNumber) { target = candidate; break; }
    }
    if (!target) { NSLog(@"Could not find the choreography window to record."); return; }

    if ([[NSFileManager defaultManager] fileExistsAtPath:url.path] &&
        ![[NSFileManager defaultManager] removeItemAtURL:url error:nil]) {
      NSLog(@"Could not replace existing recording at %@", url.path);
      return;
    }
    NSError *writerError = nil;
    AVAssetWriter *writer = [[AVAssetWriter alloc] initWithURL:url fileType:AVFileTypeMPEG4 error:&writerError];
    if (!writer) { NSLog(@"Could not create recording: %@", writerError); return; }
    // Capture the complete window, including its title bar, at its backing pixel size.
    const CGFloat scale = self.view.window.backingScaleFactor;
    const NSInteger width = std::max<NSInteger>(2, (NSInteger)std::round(target.frame.size.width * scale)) & ~1;
    const NSInteger height = std::max<NSInteger>(2, (NSInteger)std::round(target.frame.size.height * scale)) & ~1;
    NSDictionary *videoSettings = @{AVVideoCodecKey: AVVideoCodecTypeHEVC,
                                    AVVideoWidthKey: @(width), AVVideoHeightKey: @(height),
                                    AVVideoCompressionPropertiesKey: @{
                                      AVVideoAverageBitRateKey: @45000000,
                                      AVVideoExpectedSourceFrameRateKey: @60,
                                      AVVideoMaxKeyFrameIntervalKey: @120
                                    }};
    AVAssetWriterInput *videoInput = [AVAssetWriterInput assetWriterInputWithMediaType:AVMediaTypeVideo outputSettings:videoSettings];
    videoInput.expectsMediaDataInRealTime = YES;
    NSDictionary *audioSettings = @{AVFormatIDKey: @(kAudioFormatMPEG4AAC), AVSampleRateKey: @48000,
                                    AVNumberOfChannelsKey: @2, AVEncoderBitRateKey: @192000};
    AVAssetWriterInput *audioInput = [AVAssetWriterInput assetWriterInputWithMediaType:AVMediaTypeAudio outputSettings:audioSettings];
    audioInput.expectsMediaDataInRealTime = YES;
    if (![writer canAddInput:videoInput] || ![writer canAddInput:audioInput]) {
      NSLog(@"Could not configure movie recording inputs."); return;
    }
    [writer addInput:videoInput]; [writer addInput:audioInput];
    self.recordingWriter = writer;
    self.recordingVideoInput = videoInput;
    self.recordingAudioInput = audioInput;
    self.recordingSessionStarted = NO;
    self.recordingWriterStartAttempted = NO;

    SCContentFilter *filter = [[SCContentFilter alloc] initWithDesktopIndependentWindow:target];
    SCStreamConfiguration *configuration = [SCStreamConfiguration new];
    configuration.width = width; configuration.height = height;
    configuration.minimumFrameInterval = CMTimeMake(1, 60);
    configuration.queueDepth = 5;
    configuration.capturesAudio = YES;
    configuration.sampleRate = 48000;
    configuration.channelCount = 2;
    configuration.showsCursor = NO;
    SCStream *stream = [[SCStream alloc] initWithFilter:filter configuration:configuration delegate:self];
    self.captureStream = stream;
    NSError *outputError = nil;
    if (![stream addStreamOutput:self type:SCStreamOutputTypeScreen sampleHandlerQueue:self.recordingQueue error:&outputError] ||
        ![stream addStreamOutput:self type:SCStreamOutputTypeAudio sampleHandlerQueue:self.recordingQueue error:&outputError]) {
      NSLog(@"Could not configure window capture: %@", outputError);
      self.captureStream = nil; self.recordingWriter = nil; return;
    }
    [stream startCaptureWithCompletionHandler:^(NSError *captureError) {
      dispatch_async(dispatch_get_main_queue(), ^{
        if (captureError) {
          NSLog(@"Could not start window recording: %@", captureError);
          self.captureStream = nil; self.recordingWriter = nil; return;
        }
        NSApp.keyWindow.title = [NSString stringWithFormat:@"Recording — %@", url.lastPathComponent];
      });
    }];
  }];
}

- (void)stream:(SCStream *)stream didOutputSampleBuffer:(CMSampleBufferRef)sampleBuffer ofType:(SCStreamOutputType)type {
  if (!CMSampleBufferDataIsReady(sampleBuffer) || !self.recordingWriter) return;
  if (type == SCStreamOutputTypeScreen) {
    // ScreenCaptureKit also sends idle, blank, and suspended notifications as
    // sample buffers. Only complete frames contain a fresh image to encode.
    CFArrayRef attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, false);
    if (!attachments || CFArrayGetCount(attachments) == 0) return;
    NSDictionary *frameInfo = (__bridge NSDictionary *)CFArrayGetValueAtIndex(attachments, 0);
    NSNumber *frameStatus = frameInfo[SCStreamFrameInfoStatus];
    if (frameStatus.integerValue != SCFrameStatusComplete && frameStatus.integerValue != SCFrameStatusStarted) return;
    if (!self.recordingSessionStarted && !self.recordingWriterStartAttempted) {
      self.recordingWriterStartAttempted = YES;
      CMTime timestamp = CMSampleBufferGetPresentationTimeStamp(sampleBuffer);
      @try {
        if (self.recordingWriter.status != AVAssetWriterStatusUnknown || !CMTIME_IS_VALID(timestamp) || !CMTIME_IS_NUMERIC(timestamp)) {
          NSLog(@"Recording cannot start (writer status %ld, timestamp %@)", (long)self.recordingWriter.status, CFBridgingRelease(CMTimeCopyDescription(kCFAllocatorDefault, timestamp)));
          dispatch_async(dispatch_get_main_queue(), ^{ [self stopRecording]; });
          return;
        }
        if (![self.recordingWriter startWriting]) {
          NSLog(@"Could not start recording writer: %@", self.recordingWriter.error);
          dispatch_async(dispatch_get_main_queue(), ^{ [self stopRecording]; });
          return;
        }
        [self.recordingWriter startSessionAtSourceTime:timestamp];
        self.recordingSessionStarted = YES;
      } @catch (NSException *exception) {
        NSLog(@"Recording writer threw while starting: %@ — %@", exception.name, exception.reason);
        dispatch_async(dispatch_get_main_queue(), ^{ [self stopRecording]; });
        return;
      }
    }
    if (self.recordingVideoInput.readyForMoreMediaData && ![self.recordingVideoInput appendSampleBuffer:sampleBuffer]) {
      NSLog(@"Could not append video frame: %@", self.recordingWriter.error);
      dispatch_async(dispatch_get_main_queue(), ^{ [self stopRecording]; });
    }
  } else if (type == SCStreamOutputTypeAudio && self.recordingSessionStarted && self.recordingAudioInput.readyForMoreMediaData) {
    if (![self.recordingAudioInput appendSampleBuffer:sampleBuffer]) {
      NSLog(@"Could not append audio sample: %@", self.recordingWriter.error);
      dispatch_async(dispatch_get_main_queue(), ^{ [self stopRecording]; });
    }
  }
}

- (void)stopRecording {
  [self stopRecordingWithCompletion:nil];
}

- (BOOL)isRecording {
  return self.captureStream != nil || self.recordingWriter != nil;
}

- (void)finishRecordingStop {
  self.recordingStopInProgress = NO;
  NSArray<dispatch_block_t> *completions = [self.recordingStopCompletions copy];
  [self.recordingStopCompletions removeAllObjects];
  for (dispatch_block_t completion in completions) completion();
}

- (void)stopRecordingWithCompletion:(dispatch_block_t)completion {
  if (completion) [self.recordingStopCompletions addObject:[completion copy]];
  if (self.recordingStopInProgress) return;
  self.recordingStopInProgress = YES;
  SCStream *stream = self.captureStream;
  if (!stream) {
    dispatch_async(dispatch_get_main_queue(), ^{ [self finishRecordingStop]; });
    return;
  }
  self.captureStream = nil;
  [stream stopCaptureWithCompletionHandler:^(NSError *error) {
    dispatch_async(self.recordingQueue, ^{
      AVAssetWriter *writer = self.recordingWriter;
      if (!writer) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self finishRecordingStop]; });
        return;
      }
      if (!self.recordingSessionStarted) {
        if (writer.status == AVAssetWriterStatusWriting) [writer cancelWriting];
        [[NSFileManager defaultManager] removeItemAtURL:writer.outputURL error:nil];
        self.recordingWriter = nil; self.recordingVideoInput = nil; self.recordingAudioInput = nil;
        self.recordingWriterStartAttempted = NO;
        dispatch_async(dispatch_get_main_queue(), ^{ [self finishRecordingStop]; });
        return;
      }
      [self.recordingVideoInput markAsFinished];
      [self.recordingAudioInput markAsFinished];
      [writer finishWritingWithCompletionHandler:^{
        dispatch_async(dispatch_get_main_queue(), ^{
          if (writer.status == AVAssetWriterStatusCompleted) NSLog(@"Recording saved: %@", writer.outputURL.path);
          else {
            NSLog(@"Recording could not be finalized: %@", writer.error ?: error);
            [[NSFileManager defaultManager] removeItemAtURL:writer.outputURL error:nil];
          }
          NSApp.keyWindow.title = [NSString stringWithFormat:@"Barnes-Hut — %@", self.audioFile.url.lastPathComponent ?: @""];
          self.recordingWriter = nil; self.recordingVideoInput = nil; self.recordingAudioInput = nil;
          self.recordingSessionStarted = NO;
          self.recordingWriterStartAttempted = NO;
          [self finishRecordingStop];
        });
      }];
    });
  }];
}

- (void)stopAudio {
  ++_analysisGeneration;
  [self.player stop];
  [self.audioEngine stop];
  self.player = nil;
  self.audioEngine = nil;
  self.playbackFile = nil;
}

@end

@interface AppDelegate : NSObject<NSApplicationDelegate>
- (void)returnToSetup;
@property(strong) id quitKeyMonitor;
@property(strong) NSURL *selectedAudioURL;
@property(nonatomic) BOOL isShowingSetup;
@property(nonatomic) BOOL benchmarkPlayback;
@property(strong) NSWindow* window;
@property(strong) MTKView* view;
@property(strong) ViewDelegate* delegate;
@property(nonatomic,strong) dispatch_source_t interruptSource;
@property(nonatomic) BOOL terminateAfterRecording;
@end

@implementation AppDelegate
- (void)recordTrack:(id)sender {
  NSSavePanel *panel = [NSSavePanel savePanel];
  panel.title = @"Save Window Recording";
  panel.prompt = @"Record Track";
  panel.allowedContentTypes = @[UTTypeMPEG4Movie];
  NSString *baseName = self.window.title ?: @"Shape Choreography";
  baseName = [baseName stringByDeletingPathExtension];
  panel.nameFieldStringValue = [NSString stringWithFormat:@"%@.mp4", baseName];
  if ([panel runModal] == NSModalResponseOK && panel.URL) [self.delegate recordTrackToURL:panel.URL];
}

- (void)openAudio:(id)sender {
  NSOpenPanel *panel = [NSOpenPanel openPanel];
  panel.title = @"Choose an audio track";
  panel.prompt = @"Analyze and Play";
  panel.canChooseFiles = YES;
  panel.canChooseDirectories = NO;
  panel.allowsMultipleSelection = NO;
  panel.allowedContentTypes = @[UTTypeAudio];
  if ([panel runModal] == NSModalResponseOK && panel.URL) {
    [self.delegate loadAudioURL:panel.URL];
  }
}

- (BOOL)applicationShouldTerminateAfterLastWindowClosed:(NSApplication *)sender {
  return YES;
}

- (NSApplicationTerminateReply)applicationShouldTerminate:(NSApplication *)sender {
  if (![self.delegate isRecording]) return NSTerminateNow;
  self.terminateAfterRecording = YES;
  __weak AppDelegate *weakSelf = self;
  [self.delegate stopRecordingWithCompletion:^{
    AppDelegate *owner = weakSelf;
    if (owner && owner.terminateAfterRecording) {
      owner.terminateAfterRecording = NO;
      [NSApp replyToApplicationShouldTerminate:YES];
    }
  }];
  return NSTerminateLater;
}

- (void)applicationWillTerminate:(NSNotification *)notification {
  if (self.quitKeyMonitor) [NSEvent removeMonitor:self.quitKeyMonitor];
  if (self.interruptSource) dispatch_source_cancel(self.interruptSource);
  [self.delegate stopAudio];
}

- (void)applicationDidFinishLaunching:(NSNotification*)n {
  uint32_t particleCount = 30000;
  NSURL *selectedAudioURL = nil;
  float particleSizeScale = 1.0f;
  float simulationSpeed = 1.6f;
  float gravityScale = 1.0f;
  StartingShape startingShape = StartingShape::DoubleTorus;
  ForceConfig force;
  NSDictionary<NSString *, NSString *> *environment = NSProcessInfo.processInfo.environment;
  NSString *benchmarkAudio = environment[@"NBODY_VISUAL_AUDIO"];
  if (benchmarkAudio.length) {
    self.benchmarkPlayback = YES;
    force.diagnostics = true;
    force.mode = ForceMode(environment[@"NBODY_VISUAL_MODE"].intValue);
    particleCount = environment[@"NBODY_VISUAL_COUNT"].intValue;
    startingShape = StartingShape(environment[@"NBODY_VISUAL_SHAPE"].intValue);
    force.showTree = environment[@"NBODY_VISUAL_TREE"].boolValue;
    if (!force.valid() || particleCount < 100 || particleCount > 1000000 ||
        (force.mode == ForceMode::Direct && particleCount > 50000) ||
        uint32_t(startingShape) >= startingShapeCount ||
        ![[NSFileManager defaultManager] fileExistsAtPath:benchmarkAudio]) {
      fprintf(stderr, "Invalid visual benchmark configuration\n");
      [NSApp terminate:nil];
      return;
    }
    selectedAudioURL = [NSURL fileURLWithPath:benchmarkAudio];
  } else if (!presentLaunchPrompt(YES, 30000, &particleCount, &selectedAudioURL, &particleSizeScale, &simulationSpeed, &gravityScale, &startingShape, &force)) {
    [NSApp terminate:nil];
    return;
  }
  self.selectedAudioURL = selectedAudioURL;
  [self launchWithParticleCount:particleCount audioURL:selectedAudioURL particleSizeScale:particleSizeScale simulationSpeed:simulationSpeed gravityScale:gravityScale startingShape:startingShape force:force];
}

- (void)returnToSetup {
  if (self.isShowingSetup) return;
  self.isShowingSetup = YES;
  NSWindow *previousWindow = self.window;
  MTKView *previousView = self.view;
  ViewDelegate *previousDelegate = self.delegate;
  previousDelegate.paused = YES;
  [previousDelegate.player pause];
  [previousWindow orderOut:nil];

  uint32_t particleCount = self.delegate.N;
  float particleSizeScale = self.delegate.pointSizeScale;
  float simulationSpeed = self.delegate.simulationSpeed;
  float gravityScale = self.delegate.gravityScale;
  StartingShape startingShape = self.delegate.startingShape;
  ForceConfig force = self.delegate.sim->config();
  NSURL *selectedAudioURL = self.selectedAudioURL;
  BOOL supportsAudio = YES;
  BOOL shouldStart = presentLaunchPrompt(supportsAudio, particleCount, &particleCount,
      &selectedAudioURL, &particleSizeScale, &simulationSpeed, &gravityScale, &startingShape, &force);
  self.isShowingSetup = NO;
  if (!shouldStart) {
    bringViewerWindowToFront(previousWindow, self.view);
    return;
  }

  // Background analysis uses a weak owner and checks its generation on completion.
  // A force-mode change only needs to wait for an active recording to finish.
  [previousDelegate stopAudio];
  previousView.delegate = nil;
  previousView.paused = YES;
  self.isShowingSetup = YES;
  previousWindow.title = @"Preparing simulation…";
  bringViewerWindowToFront(previousWindow, previousView);
  dispatch_block_t relaunch = ^{
    (void)previousDelegate;
    self.isShowingSetup = NO;
    previousWindow.contentView = nil;
    self.selectedAudioURL = selectedAudioURL;
    [self launchWithParticleCount:particleCount audioURL:selectedAudioURL
        particleSizeScale:particleSizeScale simulationSpeed:simulationSpeed gravityScale:gravityScale startingShape:startingShape force:force];
    if (previousWindow != self.window) [previousWindow close];
  };
  if ([previousDelegate isRecording]) [previousDelegate stopRecordingWithCompletion:relaunch];
  else relaunch();
}

- (void)launchWithParticleCount:(uint32_t)particleCount audioURL:(NSURL *)selectedAudioURL particleSizeScale:(float)particleSizeScale simulationSpeed:(float)simulationSpeed gravityScale:(float)gravityScale startingShape:(StartingShape)startingShape force:(ForceConfig)force {
  if (self.quitKeyMonitor) { [NSEvent removeMonitor:self.quitKeyMonitor]; self.quitKeyMonitor = nil; }
  // Convert terminal Ctrl-C into a normal AppKit quit request so recording can finalize.
  signal(SIGINT, SIG_IGN);
  if (!self.interruptSource) {
    self.interruptSource = dispatch_source_create(DISPATCH_SOURCE_TYPE_SIGNAL, SIGINT, 0, dispatch_get_main_queue());
    dispatch_source_set_event_handler(self.interruptSource, ^{ [NSApp terminate:nil]; });
    dispatch_resume(self.interruptSource);
  }

  self.quitKeyMonitor = [NSEvent addLocalMonitorForEventsMatchingMask:NSEventMaskKeyDown
      handler:^NSEvent *(NSEvent *event) {
    NSEventModifierFlags flags = event.modifierFlags;
    NSString *key = event.charactersIgnoringModifiers.lowercaseString;
    if (self.isShowingSetup) return event;
    if ([key isEqualToString:@"s"] &&
        !(flags & (NSEventModifierFlagCommand | NSEventModifierFlagControl | NSEventModifierFlagOption))) {
      dispatch_async(dispatch_get_main_queue(), ^{ [self returnToSetup]; });
      return nil;
    }
    if ([key isEqualToString:@"f"] &&
        (flags & (NSEventModifierFlagCommand | NSEventModifierFlagControl)) ==
            (NSEventModifierFlagCommand | NSEventModifierFlagControl) &&
        !(flags & NSEventModifierFlagOption)) {
      [self.window toggleFullScreen:nil];
      return nil;
    }
    if ([key isEqualToString:@"1"]) { [(OrbitView *)self.view startCameraPath]; return nil; }
    if (event.keyCode == 49) { [self.delegate togglePause]; return nil; }
    if ([key isEqualToString:@"r"] && (flags & NSEventModifierFlagOption)) {
      if ([self.delegate isRecording]) [self.delegate stopRecording];
      else [self recordTrack:nil];
      return nil;
    }
    if ([key isEqualToString:@"r"]) { [self.delegate restart]; return nil; }
    if ((flags & NSEventModifierFlagControl) &&
        !(flags & (NSEventModifierFlagCommand | NSEventModifierFlagOption)) &&
        ([key isEqualToString:@"c"] || [key isEqualToString:@"\003"])) {
      [NSApp terminate:nil];
      return nil;
    }
    return event;
  }];
  NSMenu *mainMenu = [NSMenu new];
  NSMenuItem *fileMenuItem = [[NSMenuItem alloc] initWithTitle:@"File" action:nil keyEquivalent:@""];
  NSMenu *fileMenu = [NSMenu new];
  NSMenuItem *openItem = [[NSMenuItem alloc] initWithTitle:@"Open Audio…" action:@selector(openAudio:) keyEquivalent:@"o"];
  openItem.target = self;
  [fileMenu addItem:openItem];
  [fileMenu addItem:[NSMenuItem separatorItem]];
  [fileMenu addItemWithTitle:@"Quit Barnes-Hut" action:@selector(terminate:) keyEquivalent:@"q"];
  [fileMenuItem setSubmenu:fileMenu];
  [mainMenu addItem:fileMenuItem];
  NSMenuItem *viewMenuItem = [[NSMenuItem alloc] initWithTitle:@"View" action:nil keyEquivalent:@""];
  NSMenu *viewMenu = [NSMenu new];
  NSMenuItem *fullScreenItem = [[NSMenuItem alloc] initWithTitle:@"Toggle Full Screen"
      action:@selector(toggleFullScreen:) keyEquivalent:@"f"];
  fullScreenItem.keyEquivalentModifierMask = NSEventModifierFlagControl | NSEventModifierFlagCommand;
  [viewMenu addItem:fullScreenItem];
  viewMenuItem.submenu = viewMenu;
  [mainMenu addItem:viewMenuItem];
  NSApp.mainMenu = mainMenu;

  NSRect r = NSMakeRect(100,100,960,600);
  self.window = [[NSWindow alloc] initWithContentRect:r
    styleMask:(NSWindowStyleMaskTitled|NSWindowStyleMaskClosable|NSWindowStyleMaskResizable)
    backing:NSBackingStoreBuffered defer:NO];
  self.window.releasedWhenClosed = NO;
  self.window.collectionBehavior = NSWindowCollectionBehaviorFullScreenPrimary;
  self.window.title = [NSString stringWithFormat:@"Barnes-Hut — %@", [NSString stringWithUTF8String:startingShapeName(startingShape)]];
  id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
  self.view = [[OrbitView alloc] initWithFrame:r device:dev];
  self.view.colorPixelFormat = MTLPixelFormatBGRA8Unorm_sRGB;
  self.view.depthStencilPixelFormat = MTLPixelFormatDepth32Float;
  self.view.clearDepth = 1.0;
  self.view.clearColor = MTLClearColorMake(0.0,0.0,0.0,1);
  self.view.preferredFramesPerSecond = 60;
  self.delegate = [[ViewDelegate alloc] initWithView:self.view particleCount:particleCount particleSizeScale:particleSizeScale simulationSpeed:simulationSpeed gravityScale:gravityScale startingShape:startingShape force:force];
  self.delegate.benchmarkPlayback = self.benchmarkPlayback;
  self.view.delegate = self.delegate;
  self.window.contentView = self.view;
  bringViewerWindowToFront(self.window, self.view);
  if (selectedAudioURL && !force.controlled) {
    [self.delegate loadAudioURL:selectedAudioURL];
  }
}
@end

int main(int argc, const char** argv){
  @autoreleasepool {
    NSApplication* app = [NSApplication sharedApplication];
    [app setActivationPolicy:NSApplicationActivationPolicyRegular];
    AppDelegate* d = [AppDelegate new];
    app.delegate = d;
    [app run];
    return 0;
  }
}
