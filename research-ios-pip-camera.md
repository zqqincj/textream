# iOS PiP + 原生相机研究要点

- Apple AVPictureInPictureController 官方文档：https://developer.apple.com/documentation/avkit/avpictureinpicturecontroller
  - PiP 是系统提供的浮动可调整窗口。
  - 应用可配置内容源、播放委托、是否允许跳过媒体，并通过 invalidatePlaybackState 刷新播放状态。
  - 系统拥有 PiP 窗口及其控件，不支持直接自定义系统按钮颜色。

- Apple AVPictureInPictureSampleBufferPlaybackDelegate 官方文档：https://developer.apple.com/documentation/avkit/avpictureinpicturesamplebufferplaybackdelegate
  - sample-buffer PiP 必须实现 setPlaying、isPlaybackPaused、timeRange、skipByInterval 等回调。
  - setPlaying 表示系统/用户请求开始或暂停播放；isPlaybackPaused 决定系统播放 UI 的状态。

- Apple 多任务相机文档：https://developer.apple.com/documentation/avkit/accessing-the-camera-while-multitasking-on-ipad
  - 系统同一时间只允许一个 App 使用摄像头。
  - 其他 App 使用摄像头时，当前 App 的 AVCaptureSession 可能被中断。

- 第三方提词器公开说明：https://teleprompter.works/faq/can-the-teleprompter-float-over-other-apps-on-iphone/
  - 明确说明其浮窗使用 iOS Picture in Picture，可显示在系统 Camera、TikTok、Instagram、Zoom 等 App 上方。
  - 原生相机负责录制，提词 App 只显示 PiP 脚本窗口。
  - PiP 内提供播放/暂停、上一段、下一段控件。
  - 其浮窗模式与 App 内 Camera mode 分开；公开说明强调浮窗不是录屏或相机替代品。

- VoiceScroll 公开说明：https://www.voice-scroll.com/blog/floating-teleprompter-iphone-pip
  - 浮窗使用 Apple 内置 PiP，脚本显示在其他相机 App 上方。
  - 原生/第三方相机 App 负责录制，浮窗主要作为脚本显示和滚动控制。
  - 说明浮窗不是自定义覆盖层，也不会把文字烧录到相机视频中。

Textream 当前问题：PromptSessionController.handleSceneBecameInactive 在 PiP 进入后台后启动 SpeechFollower.startBackgroundAudioEngineCapture()，该方法把 AVAudioSession 切换到 playAndRecord/measurement 并启动 AVAudioEngine。这会与原生 Camera 的摄像头/麦克风资源和 AVKit PiP 状态发生冲突，日志表现为 AVKit setPlaying(false)、PiP 画面/控件暗灰。

推荐方向：保留现有 AVSampleBuffer PiP 架构；当 PiP 要覆盖原生 Camera 时释放 Textream 的 capture session，不启动后台 AVAudioEngine，不切换音频会话到 measurement；改用 classic/timer 驱动的定速滚动，继续由 PiP 的系统控件提供播放、暂停、快退和快进。Word Tracking 需要麦克风，原生 Camera 占用麦克风时应自动降级为定速滚动或明确提示，而不是继续抢麦克风。
