[English](README.md) | 中文

# System Check

把给 [hakios-alioth](https://github.com/xiongnemo/hakios-alioth)（Redmi K40 / POCO F3 / 小米 Mi 11X 上的 iOS 16.5）写的
几个检测应用合成一个：一个 App，十一个标签页。目前只在这个移植上试过。

| 标签 | 原来的应用 | 做什么 |
|---|---|---|
| GPU | GPU Check | 把 iOS 游戏可能用到的图形能力逐项测一遍：OpenGL ES 1/2/3、纹理和压缩格式、扩展、上屏、GLKit、CADisplayLink、Core Image、Metal、SceneKit、SpriteKit。每项 PASS / FAIL / SKIP；把应用带崩或卡住的记 CRASHED / HUNG，以后跳过 |
| Metal | Metal Check | 应用能找到的 Metal：系统、GPU 内核服务、Metal 的设备发现、移植的驱动用到的私有部分。Metal 没有自己的设备时，由应用注册移植的驱动，再跑大约一百个小测试：命令队列、清屏、三角形、compute、纹理、混合、深度和模板、4x MSAA 及其 resolve、heap、function constant、blit、SIMD-group 和 quad 函数（shuffle-and-fill、rotate、ballot 和表决，按每个线程报告的宽度核对）、SIMD-group 矩阵（8x8 乘法、转置的读和写、半精度）、4x 下的采样点位置、原子操作、threadgroup 内存、遮挡查询、MetalPerformanceShaders 的图像内核、SpriteKit、SceneKit、MTKView。从 1.6 起还测一帧的开销（`metal.perf.*`，见下）：按一款 Unity 游戏的尺寸和格式（673 x 1458，4x MSAA 的 RG11B10Float + Depth32Float_Stencil8，100 次绘制）画一个场景 pass，一种着色器每个像素用 16 个局部数组（照 Unity 的 HLSLcc 写 D3D 可索引临时数组的写法），另一种是重的卡通风格着色器（32 次纹理采样，含 4x4 PCF 阴影；25 对 dfdx/dfdy），都计时并逐像素核对；只读模板的纹理视图（X32_Stencil8、Stencil8）、8 位和 16 位整数顶点格式读进 float（不归一化）、移植的翻译器每条路上的局部数组；另有只在要求时才跑的 30 秒这种帧（`metal.stress`）。大部分着色器来自 [ios-alioth-devtools](https://github.com/xiongnemo/ios-alioth-devtools)，一部分在手机上现编（1.6 新加的全是）。从 1.8 起，Scene 页查出的每一类驱动 bug 也各有一个用例（`metal.sampler.index`、`metal.varying.matrix`、`metal.target.float`、`metal.sample.edge`、`metal.texture3d`、`metal.packed16`、`metal.gputime`，见下），答案都精确。从 1.9 起还有照 Yamanote Rush 和苹果地图画的东西设的用例、K40 移植版的 GPU 计数器（`gpu.supply`、`gpu.hangs`、`gpu.dropped`），以及那款游戏碰到的 GPU 卡死的前提条件（`metal.prog.overlap`，见下）。从 1.9.1 起还测苹果地图那样的大块分配有没有地方放（`metal.mem.room`，见下）。不测 MapKit：它的地图数据要苹果的服务器（地图用 [Map](https://github.com/xiongnemo/ios-map) 测） |
| Video | VideoCheck | 用 AVPlayer 和 AVPlayerLayer 循环播放内置的 6 秒测试视频（ffmpeg 的 testsrc2），报告播放器状态 |
| Sensors | Sensor Check | 每个传感器和硬件输入实时显示：光线、距离、加速度计、陀螺仪、磁力计、气压、计步、指南针、定位、电池、麦克风、摄像头、蓝牙、方向、音量键、屏幕帧率、触摸、振动 |
| Motion | Motion Test | 一部 3D 的手机跟着这台手机转（Core Motion 的姿态），下面是加速度计、陀螺仪、设备运动的数值 |
| GPS | （新） | 仿 GPS Status：卫星天空图、每颗卫星的信号柱、定位状态（在视和参与定位的卫星数、精度、坐标、高度、速度、航向）。两路数据并列：iOS 自己的（Core Location），以及移植内核从基带读到的卫星（sysctl `kern.hakios.gnss`；iOS 不给应用卫星列表，所以别的设备上只有前一路） |
| Effects | （新） | Telegram 一类应用在 iOS 16 上的“毛玻璃”拆成单项，每项在移动的内容上跑 10 秒：帧率、迟到的帧、最慢的一帧。有 UIVisualEffectView、CABackdropLayer 的模糊、colorMatrix 和 variableBlur、玻璃胶囊、弹簧面板、缩略图滚动、摄像头实时画面，最后是应用自己用 Metal 画的玻璃着色器作对比。照公开的事实自己写的，没有 Telegram 的代码。这些场景也可以定格显示，每个一张静止画面，供截图（见下面的 URL） |
| Pixels | （新） | 逐像素检查 Metal 画的、以及 Core Image 经 Metal 画的，对照应用自己算出的参考：大约 60 个 Core Image 滤镜和 3 个 CIKL 内核对照 Core Image 的软件渲染器，软件渲染器什么都不画时对照应用自己算的滤镜算术（公式有文档的那些滤镜）或 OpenGL ES 上的 Core Image（`vs GL`）（看 PSNR，模糊和重采样看最大误差）；设备提供的每种像素格式（上传、清屏、绘制、混合、最近点和线性采样、生成 mipmap、blit、两种压缩格式）对照逐格式的算术；MetalPerformanceShaders 的图像内核对照 vImage；三角形、4x MSAA、深度、模板和 13 种混合模式对照一个小光栅化器；常量缓冲区绑在不是 64 的倍数的偏移上（两个着色阶段、常量下标和每个像素自己选的下标、两个命令缓冲区之间改写字节），精确比较；建在应用自己内存上的缓冲区（`newBufferWithBytesNoCopy`：GPU 读和写、建在这种缓冲区上的纹理、`didModifyRange`、只经参数缓冲区访问的缓冲区、释放回调何时调用、不对齐的内存被拒绝），精确比较，设备不给这种缓冲区时为 SKIP。每项记 PSNR、最大误差和 NaN 个数；失败的项在 Documents 里留下实际、参考和差值三张 PNG |
| Scene | （1.7 新增） | 一个像游戏的 Metal 画面，全屏跑 30 秒：一列六节车厢的电车沿环线穿过城市（噪声生成的地形、320 栋实例化的楼房和程序生成的窗户、铁轨和枕木、电线杆和路灯、alpha 测试的树、天空、尘土和火花），全部由应用自己生成，不用任何游戏或商店的素材。一帧的结构照手机上 Unity URP 的一帧：compute 内核摆放粒子；4096 x 2048 的阴影图集（两级级联，Depth32Float，反向 Z）；屏幕 0.6 倍大小、4x MSAA 的不透明 pass（RG11B10Float + Depth32Float_Stencil8），着色器照 Unity 的 HLSLcc 的写法写（按运行时下标读局部数组、大量常量缓冲区读取、9 到 25 次纹理采样含 PCF 阴影比较、导数）；透明 pass（玻璃、模板测试的光晕、混合的粒子）和 MSAA resolve；bloom 链（向下 6 级再向上）；色调映射加 32^3 的 3D 纹理 LUT；FXAA 和放大；alpha 混合的四边形拼成的 UI；呈现到全屏的 CAMetalLayer。每部分都计时，第 120、600、1200 帧回读并算哈希（见下） |
| Flutter | Flutter Check | （1.10）检查 Flutter 自己的渲染器——Impeller 走 Metal，Flutter 在 iPhone 上只有这一个——用的是 Flutter Check 的八项检查（它的 Dart 代码，来自 [ios-alioth-devtools](https://github.com/xiongnemo/ios-alioth-devtools)），跑在一个 Flutter 引擎里；这个引擎只为这一页带着，只在打开这一页时才启动：一个计时的动画画面、控件树回读、图形、图层、应用自己的片段着色器、模糊、经过 PNG 的图片、文字，都回读比对（见下） |
| IR | （1.11 新增） | K40 移植的红外 LED——手机顶边的红外遥控发射管——经移植的驱动 `/dev/hakios-ir` 来测（启动参数 `ir=1`：只能探测和读状态；`ir=2`：还能发帧）：设备节点、两次探测和驱动的状态逐项核对（引擎的固件和 DMA 接口、采样时钟、时钟投票和引脚是否恢复原样、能不能穿过 SMMU），另有一个单独的按钮发一个很短的测试帧。没有这个节点（iPhone，或者移植设了 `ir=0`）时每项都是 SKIP。移植从 2026-12-25 起默认 `ir=2` |

- 打开时不会自己跑：GPU、Metal、Video、Effects、Pixels、Scene、IR 各有 Run 按钮。上次启动跑到一半崩了的话，第一次按 Run 从崩掉的
  那一项后面接着跑；Run again 从头跑。（Pixels 的某项跑满 90 秒会让应用自己退出，下次同样跳过它。）Flutter 页和 Flutter Check
  一样，第一次打开就开始跑（见下）；App 重新打开时不会停在这一页。
- Metal 页的 `metal.perf.*` 既看像素也看时间。每个 pass 先跑一帧不计时，再跑 7 帧，每帧一个命令缓冲区；时间取 GPU
  的（`GPUStartTime` 到 `GPUEndTime`）中位数。下面几种情况判 FAIL：
  - `metal.perf.control`（100 次纯色绘制，无 MSAA）超过 3 ms；
  - `metal.perf.arrays`（4x 下的局部数组）超过 60 ms，或超过对照的 150 倍，或超过 `perf_tables`（同样的计算改从
    常量缓冲区读，不用局部数组）的 3 倍；
  - `metal.perf.toon`（4x）超过 25 ms，或超过对照的 40 倍。

  这些门槛来自 K40 移植上的实测（build 35）：正常时对照 0.61 ms、局部数组 29 ms（常量缓冲区那一遍 36 ms）、toon
  9.5 ms；移植的驱动把局部数组放进 scratch 内存时（`metal_split_locals=0`），局部数组要 558 ms，三道门槛全部不过。

  用倍数判，GPU 的频率就左右不了结果。这些门槛是这些用例第一次上手机之前，按那款游戏在手机上的数字定的（它的 4x
  场景 pass 约 43 ms；移植把局部数组放在 scratch 内存里的时候约 108 ms），所以定得宽。门槛就是 `metal.m` 里那几行
  `PERF_*`，每项结果里都写着实测的原始时间。
- `metal.stress` 只由 **Stress** 按钮（左上角）或 `systemcheck://metal/stress` 启动：先 `metal.register`，然后约 30
  秒连续提交命令缓冲区，每个是一个 100 次绘制的 4x pass（卡通和局部数组两种着色器轮流）加一次 compute，同时最多 3
  个在途。这期间屏幕不动。有命令缓冲区以错误结束、从提交到完成超过 2 秒、算出错的结果，或者一去不回，都判 FAIL。
  从 build 50 起，`systemcheck://metal/stress?seconds=N` 让它跑 N 秒（最多 1800 秒，可以跑到和游戏卡死 GPU 一样
  久），Stress 按钮会在它前后跑 `gpu.supply` 和 `gpu.hangs`。运行期间 GPU 卡死也判 FAIL（前后各读一次下面的卡死
  次数）。在 K40 移植上跑 600 秒通过了（30551 个命令缓冲区，没有卡死），而 Yamanote Rush 4 到 6 分钟就会让 GPU
  卡死，所以光靠这个负载复现不了那次卡死。从 build 51 起，它的绘制所用的顶点着色器还会像游戏的顶点着色器那样，每次绘制
  用 uniform 算一遍同样的东西（Mesa 在 Adreno 650 上把这部分作为 early preamble 运行）。这是对卡死原因的一个猜测，
  后来证明猜错了：关掉 early preamble 游戏照样会卡死 GPU。从 build 52 起，每一帧先画游戏卡死时那种几何：一张由约
  2.5 像素的小三角形组成的密网格，顶点带 Unity 网格顶点的那些属性（位置、法线、切线、两组 UV、颜色，经顶点描述符读取），
  并有 7 个 varying，从后往前在整个目标上画 6 遍（每帧 240 万个三角形；游戏的场景
  pass 约 270 万个），然后才是那 100 个方块绘制。从 build 53 起，这 6 层里有 4 层用“重”片元着色器来画，每个要同时在
  寄存器里放 18 到 24 个 vec4。原因是：游戏卡死 GPU 时，它的场景着色器以 128 线程宽运行，寄存器占用正好占满 Adreno 650
  的整个寄存器堆。在 K40 移植上，build 53 跑了 900 秒没有卡死 GPU，而游戏几分钟内就会卡死，所以它复现不了那次卡死。
  从 build 54 起，网格按游戏场景的方式来画：16 位索引的绘制，剔除背面（一半三角形朝向背面）。另外再加两层，把整张网格
  压进第 800 到 880 行，也就是游戏卡死的地方：那里的三角形比一个像素还小，就像远处的几何体那样。从 build 55 起，还有
  三层会画一个非常长的片元着色器（移植的编译器编出来约 9000 条指令，带分支），和一个短的着色器一次一个交替着画：游戏的场景
  着色器约 8500 条指令，远超 GPU 指令缓存的容量，而且是夹在短着色器中间画的。在 K40 移植上（2026-12-23/24），build 55
  一开始在第一次画这个着色器时就崩溃了（驱动的程序状态大小是固定的：`metal.consts.many`）。修好之后跑 900 秒，第 274 秒
  停下来：四个命令缓冲失败，GPU 并没有卡死——内核在压力测试排着半秒工作时把另一个 App 的提交丢掉了（`gpu.dropped`，
  build 59）。这个也修好之后，整整 900 秒都通过，GPU 没有卡死：和 build 53 一样，build 55 复现不了游戏的那次卡死。
  后来在 K40 移植上（2026-12-24），驱动在每次换程序的绘制之前先等 GPU 空闲（开机参数 `metal_fd_sync_prog`，从那以后
  默认开），游戏就不再卡死了：这次卡死需要两个用不同程序的绘制同时在途。build 55 的交替只换片元程序。从 build 61 起，
  交替连顶点程序和 varying 一起换：`mesh_big` 和另一个只传 2 个 varying（不是 7 个）的顶点程序轮流画。从 build 63 起，
  第 2、4 层和两层地平线都这样交替，每段 32 次绘制：每帧换 512 次顶点程序。在手机上关掉修复测过
  （`metal_fd_sync_prog=0`，2026-12-24/25）：build 61 在第 100 秒让 GPU 卡死，内核日志里的特征和游戏的一样，
  `metal.stress` 判 FAIL（4 个命令缓冲区 2 秒内没做完）；之后 build 62 和 63 各跑 900 秒，都没有卡死。所以这个压力测试
  能像游戏那样让 GPU 卡死，但很少：约 2700 秒一次，而修复之前游戏玩 30 分钟就会卡 3 到 5 次。它通过并不能证明修复在。
  修复开着（默认）时，build 63 整整 900 秒都通过（3888 个命令缓冲区；从提交到完成最长 1.58 秒）。
- `metal.prog.overlap`（build 65）改为检查这次卡死的前提条件，答案是精确的：两个用不同程序的绘制会不会同时在 GPU 上？
  它在 Run 里跑（在 `metal.msaa.reload` 之后），也在 Stress 按钮的运行里跑（在 `metal.stress` 之前）。目标 64x64，只占
  一个 tile：左半边由一个片元着色器画，它先循环 4096 到 131072 次，再给一个计数器加一（共 2048 个片元）。接着画右半边，
  它的每个片元一开始就记下计数器当时的值。记下的数小于 2048，就说明第二个绘制在第一个还没画完时就开始了。对照组用和
  左半边同一个程序画右半边（由一个模式字选出探测分支）：修复不会把这两个隔开，所以它们应该会重叠；要是从来不重叠，说明
  这个探测什么也看不见，判 SKIP。正式的一组用另一个程序画（顶点函数也不同）。在 K40 移植上，它们一重叠就判 FAIL；在别的
  GPU 上同时运行是正常的，判 SKIP 并写明看到了什么。在手机上测过（2026-12-25，每组 6 次）：修复开着时，同一个程序每次
  都重叠（最小值 0），另一个程序一次也没有（每次都是 2048），判 PASS；`metal_fd_sync_prog=0` 时，另一个程序每次都重叠
  （0），判 FAIL。
- `gpu.supply` 和 `gpu.hangs`（build 50）读 K40 移植内核的计数，读不到时判 SKIP。`gpu.supply`
  （`kern.hakios.gpu_supply`）说明 GPU 用的是哪套频率和供电表：手机自己的（开机参数 `gpu_opp=1`）还是移植原来的那套，
  只作说明。`gpu.hangs`（`kern.hakios.gpu_hangs`）总是一次运行的最后一项（之后只有 `gpu.dropped`）：开机以来 GPU
  卡死过就判 FAIL，并写明其中几次发生在这次运行期间。每次卡死，内核都会重置 GPU，并丢掉让它卡死的那个应用的工作。所以
  运行之前玩游戏时出的卡死，也会在这里显示出来。这个计数可能晚几秒才到：命令缓冲区交给 GPU 2 秒后就判失败，而内核要等
  GPU 停住满 2 秒才算卡死，这期间有新的工作进来还会重新计时。上面 build 61 的 `metal.stress` 读计数时，内核还要约 4 秒
  才记下那次卡死，于是 `gpu.hangs` 读到 0。从 build 62 起，有命令缓冲区失败、太慢或者回不来时，`metal.stress` 最多等
  10 秒，等内核的计数；这次运行里前面已有用例 FAIL、却还没记到卡死时，`gpu.hangs` 也这样等。在手机上用移植内核故意
  造的一次卡死测过（2026-12-25，build 63；开机参数 `gpu_test_hang=240`：给 GPU 一个永远等不完的等待，这里落在 300 秒
  压力测试的第 120 秒左右）：内核 2 秒内把 GPU 恢复过来，`metal.stress` 判 FAIL（“the GPU hung 1 time during the
  frames”，`kern.hakios.gpu_hangs` 从 0 变成 1），`gpu.hangs` 也判 FAIL（“1 of them during this run”），`gpu.dropped`
  同样 FAIL（GPU 停住期间丢了一个提交）。那一轮里计数早在压力测试结束前就到了，所以这段等待本身在手机上还没测到。
- `gpu.dropped`（build 59）紧跟在 `gpu.hangs` 后面跑，Run 和 Stress 按钮的运行里都有。它读
  `kern.hakios.gpu_dropped`（K40 移植的内核，2026-12-23 起才有）：开机以来内核收下、却始终没有交给 GPU 的提交数，
  这些提交的内容从来没有画出来。只要有一个就判 FAIL，并写明有几个；为 0 时通过；内核不统计这个数时判 SKIP。
  `gpu.supply` 的说明里也会在卡死次数旁边写出这个数。移植的内核以前只要另一个 App 的工作得等忙着的 GPU 超过 500 毫秒，
  就会丢掉一个提交（上面的压力测试，2026-12-23）；2026-12-24 起改成一直等（开机参数 `gpu_switch_wait`，默认开）。
  两种方式都在手机上试过（2026-12-24，build 59 的 900 秒压力测试）：旧的方式在第 285 秒丢了一个提交，`metal.stress` 和
  `gpu.dropped` 都判 FAIL（压力测试之前 `gpu.dropped` 为 0、判通过）；新的方式下同样的压力测试（build 55 的）整整 900 秒都通过。
- 从 1.8（build 41）起，Metal 页的 Run 还为 Scene 页的已知答案在 K40 移植版上查出的每一类驱动 bug 各设了一个用例。
  答案都由应用自己算出、精确比较；失败时写明读到了什么、应该是什么：
  - `metal.sampler.index`：2D 纹理通过绑定在别的索引上的 sampler state 采样：索引 1 且 0 上没绑（这个 bug：读出全
    0）、只绑 2、绑 3 且 0 上绑一个干扰的、15（最后一个）、一个函数里两张纹理互换 sampler 索引、绑定的 sampler 和
    `constexpr` sampler 同在一个函数里。每种都在原样的 varying 和算出来的坐标上各采一次。
  - `metal.varying.matrix`：顶点到片元的各种宽度的 varying——half 到 half4、float 到 float4，flat 和 smooth（4 宽的还
    有 centroid 和无透视），short、ushort、int、uint（flat）——写进 RGBA32Float、RGBA16Float、RG11B10Float、
    RGBA32Sint、RGBA32Uint。（这个 bug：half4 `[[flat]]` 被当成打包的 half 读。）
  - `metal.target.float`：(1.5, -0.5, 3, 2) 写进 RGBA16Float、RG11B10Float、RGBA32Float，不得截断。同一个函数先画进
    RGBA8Unorm，另一个函数只画进浮点格式。（这个 bug：1.075 读成 1.0。）
  - `metal.sample.edge`：在纹素中心、纹素之间、边上和边外做线性采样，用 clamp-to-edge、clamp-to-zero、repeat、
    mirrored repeat，在 kernel 和片元着色器里各做一遍；还有一个铺满视口的 pass 在原样的 varying 上采它的源，1:1 和 2
    倍各一次。（这个 bug：步长为 0 的模糊把 0.25 读成 0.18。）
  - `metal.texture3d`：4x4x4 纹理用 `replaceRegion` 上传，行和层都带填充（`bytesPerImage`）。kernel 里每个纹素都
    read、最近点采样、线性采样；片元着色器里线性和最近点采样；一个函数里 3D 纹理和 2D 纹理并列。
  - `metal.packed16`：B5G6R5Unorm、A1BGR5Unorm、ABGR4Unorm、BGR5A1Unorm（40-43）按苹果的布局，颜色通道从低位起名
    （B5G6R5Unorm：蓝在 0-4 位，红在 11-15 位）。采样苹果 GPU 清屏 (0.5, 0.25, 0.75) 时存下的字（0x8217、0x822e、
    0x84b1、0xc117），要得回那个颜色；再自己清屏、读回字来比。Pixels 页这四个格式的行也改成了同样的布局。
  - `metal.gputime`：六个已知工作量的命令缓冲区（大小交替），再加一个空的。它们的 `GPUStartTime`/`GPUEndTime` 要
    有序、不重叠、做了事的要大于 0，每个的时间要和工作量相称。K40 移植版的驱动报的是缓冲区完成的时刻，不是真正运行
    的时间，所以这个用例在那里预计会失败；它照实报告读到的数。
- 从 1.9（build 47）起，Run 还按预期结果测试 Metal 功能，照着一个 Unity 游戏（Yamanote Rush）画的东西和 Apple
  自己录下的答案来写：
  - `metal.msaa.memory`：游戏的 4x 场景 pass，用它的尺寸 673x1458：RG11B10Float 加 Depth32Float_Stencil8，先清除并
    resolve，再两次载入、在上面画、再 resolve，中间夹一个在载入的深度和模板上画的 4x BGRA8Unorm_sRGB pass。三种变体：
    游戏自己的 store action、用 StoreAndMultisampleResolve 保留 4x 颜色、以及颜色换成 BGRA8Unorm_sRGB。每个 resolve
    的每个像素都检查，错的行按区间报告。
  - `metal.ui.text`：Unity 的 UI/Default 文字（A8 字模图集 64x64、512x1024、1024x1024，加 (1, 1, 1, 0) 再乘顶点颜色，
    alpha 混合）画进 BGRA8Unorm_sRGB 和 RG11B10Float。然后在一个命令缓冲区里走完整条 UI 链：4x RG11B10Float 场景并
    resolve；它的 443x959 副本；一块采样副本的磨砂面板；一条 1825x200 的 sRGB 横幅；面板上的文字。整条链画进
    2048x1536 的 RGBA8Unorm 和 1080x2400 的 BGRA8Unorm_sRGB。
  - `metal.apple.stencil.refs`、`metal.apple.stencil.masks`、`metal.apple.ds.copy`、`metal.apple.packed.read`：取自
    [metal2vulkan](https://github.com/steelbrain/metal2vulkan) 一致性测试的四个用例，预期答案就是它录下的结果（Apple
    M3 Max）：正反面模板参考值、模板读写掩码、Depth32Float_Stencil8 两个平面的复制、经过 swizzle 读取 16 位打包格式。
  - `metal.compute.skinning`：Unity 的 GPU 蒙皮 kernel（每个顶点两根骨骼，顶点数来自常量缓冲区），以多种方式读回并
    用来绘制。它排在最后，因为卡死在它上面的 GPU 会挡住后面的一切。每次等待最多 10 秒，所以卡死只让这个用例 FAIL，
    应用继续运行。
  - `metal.compute.skinning.frame` 只由 `systemcheck://metal/skinning` 启动。它把游戏的一帧一步一步搭起来：只有
    kernel、kernel 加一次绘制、整帧（dispatch、300 次重绘制和上面的 4x pass）、先画 30 帧不带 kernel 再上整帧。遇到第一
    个卡死的步骤就停下，报告走到了哪一步。
- 从 1.9（build 48）起：
  - `metal.msaa.memory` 还在回收来的内存上跑，和游戏的纹理一样。另外三种变体每种开始前，先用一组调色板颜色画六张
    内存大小相同、布局不同（576x1808）的 4x 纹理，再往三个缓冲区里填 0x5a，全部释放，然后才建新的目标；新目标通常
    就拿到这些内存。这几种变体画的是一张“忙”的图（噪点、渐变、纯色小块），让 UBWC 压缩遇到各种各样的块。用游戏自己的
    store action 时，第一个 pass 在 tile 内存里 resolve，从不写 4x 采样，所以只靠下一个 pass 载入带来的像素只可能是
    内存里原来的东西：画面本身、调色板颜色、0x5a、零或清除色。其他值都是噪点，就像游戏里那些细横条；这会 FAIL，
    并按区间报告是哪些行。变体的注释会统计载入的像素各对上了哪一种。第三种回收内存的变体保留 4x 颜色，每个像素都算。
    build 47 的三种变体仍在，用的是干净的内存。
  - `metal.varyings.names`：每个 fragment 输入都要拿到同名 `[[user(NAME)]]` 的 vertex 输出。这个用例照搬 Yamanote
    Rush 带 RectMask2D 的 UI/Default：vertex 阶段写 COLOR0、TEXCOORD0、TEXCOORD1、TEXCOORD2，fragment 阶段读 COLOR0、
    TEXCOORD0、TEXCOORD2。第二组换了声明顺序：vertex 阶段是 TEXCOORD0、5、1，fragment 阶段是 TEXCOORD0、1、5。每个值都
    不一样，所以读错时能看出读到的是哪个输出。
- 从 1.9（build 49）起：
  - `metal.msaa.bins` 照游戏的做法画 Yamanote Rush 的第二个场景 pass：只有一个 4x RG11B10Float 颜色目标（没有深度和
    模板），先清除，再用一次绘制盖满整个目标，然后 resolve（MultisampleResolve）进一张单采样的 RG11B10Float 纹理。
    尺寸有三个：886x1918 和 779x1688，游戏在最初几秒出现细横条时就是这两个尺寸；还有 673x1458，到这个尺寸横条就没了
    （对照组）。每个像素都有自己独有的颜色（x 和 y 分散在红、绿、蓝里，每个值在 RG11B10Float 里都是精确的），所以从
    别处来的一块像素每个像素都会错，读错的像素还能看出装的是哪个像素的颜色。每次 resolve 的每个像素都检查；失败时报告
    是哪个尺寸、错的行（按区间）和错了多少像素。在 K40 移植版上，freedreno 让一个 bin 占满整个 GMEM（886x1918 是 5x5 个
    192x384 的 bin，779x1688 是 3x7 个 288x256），这样的 bin 最后 48 KB 落在 CCU 的颜色缓存下面，而 2D 引擎 resolve
    RG11B10Float 时正是经过这个缓存写的。这样的驱动在前两个尺寸会 FAIL：每个 bin 的最后几行都是错的（886x1918 是
    368-383、752-767……；779x1688 是每 256 行的最后 11 行左右）。对照组在那里能通过，因为它的 bin（4x4 个 192x368）
    停在缓存之前。
- 从 1.9（build 57）起：
  - `metal.msaa.reload` 重现 Yamanote Rush 下雨时的问题：一个在 tile 里 resolve 的 4x pass，被下一个 pass 读回。游戏
    的一帧（673x1458）里，一个 4x RG11B10Float 颜色先清除、绘制，再以 MultisampleResolve 存进一张单采样纹理；之后的
    pass 读回这个 4x 颜色，在上面画（天空；下雨时还有一个盖满整个画面的叠加反射），再 resolve 一次。K40 移植版的驱动
    在 GPU 的 tile 内存里 resolve 第一个 pass，从不写 4x 的采样，于是下一个 pass 读到的是上一帧留下的东西，连同上一帧
    叠加的反射。这个和每帧都在变大，直到成为 inf 或 NaN：雨里出现黑斑，边上是白色的泛光。Metal 规定只 resolve 的存储
    之后采样的内容未定义，但这台设备上的 Unity 依赖它们被保留。这个用例在同一个 4x 目标（带 4x Depth32Float_Stencil8）
    上跑 4 帧。pass A 清成这一帧自己的颜色，在左半边按整像素画一个矩形，然后 resolve；pass B 读回它，用 One/One 混合在
    整个目标上加 (0, 0.125, 0)，再 resolve。每帧 resolve 出来的每个像素都精确比较：最后一帧左边必须是 (1, 0.125, 0)，
    右边必须是 (0.25, 0.625, 0.75)。第二种做法让 pass B 什么都不画，这时它 resolve 出来的必须就是 pass A 的画面。读错
    的像素会说明它装的是什么：更早一帧的颜色或 0，加上每个叠过绿色的 pass B 各一份绿色（pass A 从没写过的采样），或者
    是 pass A 的颜色却少了绿色。从不在那里写采样的驱动从第一帧起就 FAIL。移植版的修复是驱动的
    `metal_tile_unresolve`（2026-12-23 起默认开启；`metal_tile_unresolve=0` 回到旧做法）：在这种读回之前把 resolve
    的结果复制回每个采样。
- 从 1.9（build 58）起：
  - `metal.consts.many`：一个片段着色器和一个计算 kernel，由应用当场生成，各有 1,400 个互不相同的浮点字面量。K40
    移植版的驱动把一个程序的状态（顶点和片段着色器的寄存器，以及着色器编译器放进常量区的每一个浮点立即数）放在一块
    固定 4 KB 的区域里，计算 kernel 的状态也一样。字面量这么多的着色器在第一次绘制时就会写出这块区域，让应用崩溃：
    System Check 55 的压力测试着色器（约 1,000 个字面量）就是这样让应用崩溃的。每个着色器从 0 开始，用
    `fma(a, s, 字面量)` 逐个加上它的字面量，s = 1 在运行时读入，这样什么都不会被折叠；每个字面量都是 2^-22 的奇数倍，
    在 0.00098 到 0.0025 之间，所以每个分量的和在 float32 里无论按什么顺序相加都是精确的。片段着色器画满 64x64 的
    RGBA32Float，kernel 写 256 个 float4；每个值都必须正好等于这个和，读错时会说明是哪种做法、错了多少个、第一个错的
    装的是什么。区域太小的驱动会在这里让应用崩溃；下次启动时把这个用例标成 CRASHED 并继续，而且它排在 Run 的末尾（后面
    只有 `metal.compute.skinning` 和 GPU 计数），崩溃挡不住几个别的用例。移植版的修复（2026-12-23 起在它的 alioth 分支里）按着色器的立即数来定这块区域的大小：在手机上，有这个修复时本用例通过，没有时应用崩溃。
- 从 1.9（build 60）起：
  - `metal.maps.satellite`（紧跟在 `metal.stencil.edges` 后面）照 K40 移植版驱动的日志，画 Apple 地图卫星视图的那个
    pass（[hakios-alioth #11](https://github.com/xiongnemo/hakios-alioth/issues/11)：在那台手机上，道路曾经画成一层
    淡淡的半透明薄纱，还有细直线从路口向外放射；当时把驱动限制成单采样就正常了；其他 4x 和模板用例在那里都能通过）。
    只画一个场景，画面由应用自己算出来：屏幕大小（手机上是 1125x2436）的 4x BGRA8Unorm 颜色和 4x
    Depth32Float_Stencil8，都是 Private，以 DontCare 载入，resolve 成单采样，pass 上挂一个可见性结果缓冲区；先用一次
    绘制清屏（模板写成 128）；再用最近邻采样画一张由纯色块拼成的“卫星图”（模板全变成 1）；然后是三条凹多边形的道路，
    每条画成三角扇再展开成三角形列表（三角形互相重叠，绕向有正有反），只写模板（等于 1 时取反，写掩码 0x03：被覆盖
    的采样最后都是 2，而且只变一次）；同样的三角形在模板为 2 的地方只往 alpha 里写 1；再在那里只往 RGB 里混合一层
    灰色；最后一条管线读取颜色附件（`[[color(0)]]`，可编程混合），在 alpha 置位的地方给颜色染色。离道路轮廓和色块
    边缘超过 2 像素的像素都要检查，三角扇内部那些边旁边的像素也算在内。为了找出原因，它用八种做法来画，每种都有自己
    的纹理和命令缓冲区：A，地图的 pass；B，同样的东西画在 64x64 上（只有一个 bin）；C，4x 纹理改成 memoryless；D，
    用清除代替 DontCare 载入；E，不挂可见性缓冲区；F，不读帧缓冲；G，单采样（对照组）；H，改用 Stencil8，不带深度。
    做错的做法会报告错了多少像素（道路上和道路外各多少）、第一个错的像素本该是什么、实际是什么（没染色的道路、没有
    道路的卫星图……），以及出错的行。2026-12-24 在手机上，移植版修复之前：A、B、C、D、E、H 出错，F（不读帧缓冲）和 G（单采样）正确，问题出在读取
    在分块里 resolve 的 4x 附件的帧缓冲。有了修复（2026-12-24 起在移植版的 alioth 分支里），八种做法全都正确；把它关掉
    （开机参数 `metal_fbread_samples=0`）后，同样这六种又会出错；地图的卫星视图在有修复时画得正确。
- 从 1.9.1（build 67）起：
  - `metal.mem.room`（紧跟在 `metal.prog.overlap` 后面）照 Apple 地图要过的东西去要——每个 48 MB 的共享缓冲区，一次
    一个，直到手里有 32 个（1.5 GB），再要地图的 4x 深度纹理（1125x2436 Depth32Float_Stencil8，Private）——遇到第一个
    被拒绝的就 FAIL，并说出建成了几个，因为在 K40 移植版上，每个 Metal 缓冲区和纹理原来都建在内核里同一段放大块数据
    缓冲区的地址范围里（约 2 GB，所有应用、IOSurface 和内核自己的数据共用），开过几个 Metal 应用后就找不到够大的空当，
    地图的请求被拒绝，画不出地图（移植版的修复 `gpu_umem`，2026-12-25 起在它的 alioth 分支里默认开，改把大缓冲区放在应用自己的内存里）；每个缓冲区
    建好时还要检查：新内存读出来是零，GPU 复制到的是 CPU 写的字，CPU 读得到 GPU 填的 64 KB（应用的内存上限留下的空间不够它要的全部、约 1.8 GB 时跳过：系统会在半路结束应用）。
- build 74（还没发布）：
  - `metal.depth.split`（紧跟在 `metal.prog.overlap` 后面；[hakios-alioth #19](https://github.com/xiongnemo/hakios-alioth/issues/19)）
    用一张 Depth32Float 深度附件加一张 Stencil8 模板附件来画，同一个 pass 里两张纹理，和 Subway Surfers、Temple Run、
    Hungry Shark 一样。分四列：第一个 pass 在其中三列标上深度和模板，在两个测试都通过的地方画绿色（只有第 1 列）；第二个
    pass 把两者都加载进来，在两个测试都通过的地方画蓝色（只有第 3 列）。这种管线被拒绝时 FAIL（这几个游戏在 K40 移植版
    kit 1.14 上遇到的就是这个：黑屏或青色屏），哪个测试没起作用、或者哪个分量没从一个 pass 留到下一个 pass，也 FAIL。手机上（2026-12-26）：移植版没有修复时 FAIL（管线被拒绝），有修复时 PASS（开机参数 `metal_split_zs`，2026-12-26 起在它的 alioth 分支里默认开）。
- build 75（还没发布）：七条着色器语言的检查，排在 `metal.depth.split` 后面。做法是把 iOS 27.2 自带的着色器库在电脑上全部过一遍 K40
  移植版的翻译器，凡是被拒绝或者算错的，都用我们自己写的着色器做成检查：
  - `metal.clip.one`：只有一个裁剪平面、写成 `float d [[clip_distance]]`（不是数组）。
  - `metal.lod.query`：`calculate_clamped_lod` 和 `calculate_unclamped_lod`。
  - `metal.pack.srgb`：`pack_float_to_srgb_unorm4x8` 和 `unpack_unorm4x8_srgb_to_float`，曲线只作用在颜色上，不碰 alpha。
  - `metal.ints.more`：`abs`、`reverse_bits`（包括 16 位）、`rotate`、`addsat`、`subsat`、`min3`、`max3`、`median3`，以及八个线程一起减的原子数。
  - `metal.quad.index`：线程在四元组里的位置、四元组在线程组里的编号。
  - `metal.copy.struct`：一个装着纹理和几个数的结构体，拷进局部变量、交给函数去改，调用者必须看得到改动（以前会丢，Memoji 的灯光就没了）。
  - `metal.global.texture`：在函数外面绑定的纹理（Metal 4，iOS 26 起；更早的系统跳过）。
  - 手机上（2026-12-28，iOS 27 移植版）：Metal 页 145 条里 140 条 PASS、0 条 FAIL、5 条 SKIP。第一轮时 `metal.ints.more`、`metal.copy.struct`、
    `metal.global.texture` 是 FAIL：前两条是移植版的错误，已经改好；最后一条是检查自己写得不对。
- build 77（还没发布）：四条应用从 A9 或 A11 起就可以指望的能力，排在上面几条后面：
  - `metal.signed.base`：`baseVertex` 为负数的索引绘制（索引 3、4、5 加上 -3）。
  - `metal.vertex.stride`：编码时才给出步长的顶点布局（iOS 17 起；更早的系统跳过）。一个 pass 里用两种步长，四个设置步长的调用都走一遍。
  - `metal.icb.compute` 和 `metal.icb.render`：由 CPU 写好的间接命令缓冲。执行其中一段两次，中间重置一条；空位和 `instanceCount` 为 0
    的绘制都不能有任何效果，范围外的命令不能执行。设备自报的芯片更老、又不提供这种缓冲时跳过。
  - 手机上（2026-12-28，iOS 27 移植版）：Metal 页 149 条里 144 条 PASS、0 条 FAIL、5 条 SKIP。`metal.vertex.stride` 第一轮是 FAIL，移植版和检查
    都错了：两边都把 `MTLBufferLayoutStrideDynamic` 当成 Metal 导出的符号去找，而它是头文件里的常量。
- build 78（还没发布）：十二条应用从 A9 起就可以指望的能力：
  - `metal.occlusion.reset`：两个 render encoder 把各自的片元数记进同一个 visibility result buffer。
  - `metal.sampler.compare`：深度采样器的全部八种比较函数，由应用设置和写在着色器里的都测。
  - `metal.depth.gather`：对深度纹理做 `gather_compare`，带偏移和边缘夹取。
  - `metal.arrays.direct`：每个线程用自己的下标从数组里选纹理和采样器。
  - `metal.volume.astc`：由 ASTC 块组成的 3D 纹理，连同各级 mip。
  - `metal.int64.bits`：64 位整数的位域和位反转，包括跨越高低两半的情况。
  - `metal.depth.resolve`、`metal.depth.resolve2`、`metal.depth.resolve.s8`：4 倍和 2 倍采样的深度附件解析到 sample 0，单独做一次，再带着必须保持不变的模板做一次。`metal.depth.samples` 手工读出各个采样（最小值和最大值）。
  - `metal.render.buffer.barrier`：顶点函数和片元函数写进缓冲区的内容，由同一个 pass 里的下一次绘制读出。
  - `metal.icb.compute.barrier`：间接命令缓冲里的四次 dispatch，每一次都接着上一次的结果算。
  - 手机上（2026-12-28，iOS 27 移植版，开着默认关闭的 `metal_apple3=SystemCheck`）：Metal 页 161 条里 155 条 PASS、0 条 FAIL、6 条 SKIP。多出来的一条 SKIP 是 `metal.prog.overlap`：开着这个开关时，移植版不让两次会写缓冲区的绘制同时执行，这条检查就没有东西可看。iOS 16.5 移植版还没有跑过这些。
- build 79（还没发布）：一条检查，排在 `metal.prog.overlap` 后面：`metal.buffer.nocopy`，直接用应用自己的内存做缓冲区（`newBufferWithBytesNoCopy:`）。
  缓冲区建好以后 CPU 再写的内容，GPU 要能读到；GPU 写的内容，命令缓冲区完成后 CPU 要能看到。256 KB，来回两轮，释放回调只调用一次。
  - 手机上（2026-12-28，iOS 27 移植版，开着默认关闭的 `metal_apple3=SystemCheck metal_nocopy=SystemCheck`）：Metal 页 162 条里 157 条 PASS、0 条 FAIL、5 条 SKIP。开着这个开关时 `metal.prog.overlap` 又有东西可看了，结果是 PASS。
- build 80（还没发布）：三条检查，排在 `metal.buffer.nocopy` 后面：
  - `metal.texture.nocopy`：直接用应用自己的内存做贴图。CPU 写、GPU 读，再反过来；提交前写入和两个方向的拷贝都查；内存在最后一次使用之后只释放一次。
  - `metal.apple3.patch.triangle`、`metal.apple3.patch.quad`：曲面细分的三角形和四边形，把像素和细分系数应有的结果逐个对比：整数和小数划分、系数缩放、索引、实例，以及系数为 0 而被略去的面片。
  - 手机上（2026-12-29，iOS 27 移植版，开着默认关闭的 `metal_apple3=SystemCheck metal_nocopy=SystemCheck metal_nocopy_tex=SystemCheck`）：Metal 页 165 条里 160 条 PASS、0 条 FAIL、5 条 SKIP。
- build 81（还没发布）：三条检查，排在 `metal.apple3.patch.quad` 后面：
  - `metal.depth.extrema`：用 Metal 自己的 `depthResolveFilter`，把多重采样的深度附件解析成最小和最大的采样，2 倍和 4 倍各一次，43,216 个像素逐个和采样比对。
  - `metal.apple3.textures31`：两个阶段都在 0、16、30 号位置绑定贴图，两次绘制之间全部换掉。
  - `metal.apple3.textures.full`：两个阶段各 31 个位置，每次绘制全部读一遍，每次只换其中一个。
  - 手机上（2026-12-29，iOS 27 移植版，参数和 build 80 相同）：Metal 页 168 条里 163 条 PASS、0 条 FAIL、5 条 SKIP。
- build 82（还没发布）：十条检查，排在 `metal.apple3.textures.full` 后面：
  - `metal.xr.packed`：四种扩展颜色格式，小于 0 和大于 1 的值、sRGB、CPU 读到的字节、成对的视图。
  - `metal.apple3.arrays.dimensions`、`metal.apple3.arrays.argument`：立方体、3D、深度贴图的数组，下标在运行时才定，直接绑定和放进参数缓冲区各一次。
  - `metal.apple3.patch.resources`、`metal.apple3.patch.msaa`：曲面细分的第二阶段读取贴图和常量；2 倍和 4 倍采样。
  - `metal.binary.archive`：把管线放进归档、写出、重新打开、命中，以及归档里没有时按要求拒绝。
  - `metal.icb.compute.range`、`metal.icb.render.range`、`metal.icb.compute.encode`、`metal.icb.render.encode`：执行范围、甚至命令本身由 GPU 写入的间接命令缓冲。
  - 手机上（2026-12-29，iOS 27 移植版，给 SystemCheck 开着默认关闭的 `metal_apple3`、`metal_nocopy`、`metal_nocopy_tex`、`metal_xr`、`metal_archive`、`metal_icb_gpu`）：Metal 页 178 条里 173 条 PASS、0 条 FAIL、5 条 SKIP。
- build 83（还没发布）：三条检查，排在 `metal.icb.render.encode` 后面：
  - `metal.binary.archive.payload`：针对 iOS 27 移植版自己的驱动，它的归档里直接带着编译好的着色器。查文件里有一个计算阶段和两个渲染阶段；改动一位的文件要被拒绝；归档打开后删掉文件，里面的计算程序仍然能跑（逐个比对 32 个数）。
  - `metal.icb.render.indexed`：由 GPU 写入的带索引绘制，16 位和 32 位索引、带偏移、负的基准顶点，执行范围固定或由 GPU 给出（比对 128 个像素）。
  - `metal.xr.round`：四种扩展颜色格式每次写入都要取整：清屏、绘制、连续叠加八层、计算写入，再查 CPU 读到的字节。
  - 手机上（2026-12-29，iOS 27 移植版，参数和 build 82 相同，只是用 `metal_xr_round=SystemCheck` 代替 `metal_xr`）：Metal 页 181 条里 176 条 PASS、0 条 FAIL、5 条 SKIP。
- build 84（还没发布）：十三条检查，排在 `metal.xr.round` 后面：
  - `metal.depth.transient.mip`：自己不占内存的多重采样深度附件，解析到贴图的第二级；2 倍和 4 倍采样，分别取第一个、最小和最大的采样；相邻的级别不能被改动。
  - `metal.apple3.patch.sparse32`、`metal.apple3.patch.perpatch`：32 个控制点、系数最大 16 的曲面细分，两个和三个浮点数的属性放在相隔很远的位置，还有整个面片共用的数值。
  - `metal.xr.mrt.resolve`：同一趟里扩展颜色和普通颜色一起画，各有自己的写入掩码和混合；1、2、4 倍采样。
  - `metal.icb.compute.slots`、`metal.icb.render.slots`：由 GPU 写入的命令，每条有自己的资源，重置后再用。
  - `metal.int64.wide`：64 位乘法（含高半部分）、除法、余数、进位和移位，有符号和无符号都查。
  - `metal.limit.width16384`、`metal.limit.height16384`、`metal.limit.shared16384`、`metal.limit.threads512`、`metal.limit.fragment60`、`metal.limit.color32`：边长 16384 的贴图、16 KB 线程组内存、每组 512 个线程、片元函数的 60 个输入数值、每个采样 32 字节的颜色。
  - 手机上（2026-12-29，iOS 27 移植版的默认状态，没有为这些写任何参数）：Metal 页 194 条里 189 条 PASS、0 条 FAIL、5 条 SKIP。
- **Scene** 页的 Run（或 `systemcheck://scene/run`，可带 `?seconds=N&scale=S&cbs=6|2|1&view=名字&resolve=opaque`）
  先预热 1 秒，再计时 N 秒（默认
  30）。场景里的时间是帧号 / 60，随机种子和相机路径固定，所以第 K 帧每次都是同一张画面。测量：fps；相邻两次呈现之间的
  帧时间（p50、p95、p99、最大值）；等 drawable 的时间；CPU 编码的时间；一帧每部分的 GPU 时间——shadow（含 compute
  内核）、opaque、transparent（含 resolve）、bloom、post、final（含 UI）——每部分一个命令缓冲区，用 `GPUStartTime` 到
  `GPUEndTime` 计时（`cbs=2`：改成一帧两个命令缓冲区，前五部分一个、final 一个，跟那款游戏提交的方式一样，只计这两个的
  时间）。有命令缓冲区以错误结束、或从提交到完成超过 2 秒（同 `metal.stress`），或一帧 10 秒还没回来，判 FAIL。
  - 然后把第 120、600、1200 帧再画一遍并回读：带 UI 的屏幕画面（final pass 另画一遍到一张纹理里）和后处理之前 resolve
    出来的场景，各算一个哈希（FNV-1a，64 位），并存一张 64 像素宽的画面 PNG。计时那一段里已经画到过的帧画了两遍，两遍必须
    逐字节相同。哈希用来比较同一个版本在同一台手机上的多次运行：驱动的着色器编译器有改动时，字节可能变了而肉眼看不出差别
    （那时就比 PNG）。
  - `scale` 是 3D pass 占屏幕的比例（0.25 到 1；默认 0.6，K40 移植上是 675 x 1462；`0.5985` 就是那款游戏的
    673 x 1458）。`seconds=0` 只画那三帧。
  - 已知答案（build 38）：不透明 pass 一开始在屏幕左边缘画四小块，每个回读的场景里都逐位核对——A，画在另一块后面的一块
    必须被深度测试挡住；B，画在前面的一块必须显示；C，经场景的顶点描述符画的一块（索引绘制）；D，由场景的实例缓冲区摆放
    的一块。最后画的天空不能盖住它们。有一块不对就判 FAIL，记录里写出它实际是什么颜色。它们的颜色来自片段阶段的常量
    （build 39）。
  - 场景之外的已知答案（build 39），在画帧之前做一次，每项在记录里一行 `known:`：32^3 的 3D 纹理 LUT 回读它的纹素
    （read、在纹素中心用最近点和线性采样，以及在片段着色器里线性采样）；同一个颜色经五条路径（片段常量；half4 和 float4
    varying，flat 和平滑）写进 RGBA16Float 和 RG11B10Float，逐位核对；还有色调映射 / LUT 那一遍本身，用八个已知颜色，
    带 LUT 和不带 LUT 各一次。有一项不对就判 FAIL。从 build 40 起这一遍还拆开来测：每一块（原样输出输入、常量、只做
    ACES、只做暗角、bloom 纹理、LUT、输入纹理的尺寸、bloom 的模糊和预滤波、带和不带 3D 纹理的整遍、先清目标再画）各是
    一条管线，用同样的颜色分别写进 RGBA8Unorm_sRGB、RGBA8Unorm、RGBA16Float，每种格式一行 `known:`。
    `lut=off`、`tonemap=off`、`bloom=off`、`vignette=off`、`fxaa=off` 去掉对应的那一级；每个回读的帧还另存
    色调映射 / LUT 那一遍的输出（`scene-0120-post.png`），记录里写 bloom 的均值和最大值。
  - `view=` 显示某一级而不是成品画面：`hdr`（resolve 出来的场景，只做简单的色调映射：没有 bloom、LUT、暗角、FXAA）、
    `post`（色调映射 / LUT 那一遍，FXAA 之前）、`depth`、`normal`、`albedo`、`nodepth`（关掉深度测试的纯色：到底画出了
    什么）、`shadow`（阴影图集）。`resolve=opaque` 在不透明 pass 里就做 MSAA resolve，跳过透明 pass。每张画面旁边另存
    一张 resolve 出来的场景缩略图（`scene-0120-hdr.png`），记录里写它的均值、范围，以及有多少像素跟中心不同。
  - GPU 时间：K40 移植的驱动里，命令缓冲区的 `GPUStartTime`/`GPUEndTime` 是处理器记下的（从工作提交、或前一个缓冲区完成，
    到看到这一个完成），几个缓冲区一起完成时，某一部分的时间并不是它自己的。每帧的跨度（第一个缓冲区开始到最后一个结束）
    在各种模式下都会记录；`cbs=1` 把整帧放进一个命令缓冲区。各 pass 的 GPU 时间要用驱动的 `metal_gpu_trace=1`。
  - 写入：`Documents/scene.log`（追加）、`scene.csv`（每帧一行：上面那些时间、每个命令缓冲区的 GPU 时间、错误）、
    `scene-0120.png`、`scene-0600.png`、`scene-1200.png`。总结是控制台上的一行 `scene: PASS ...` 或
    `scene: FAIL ...`，前面每个回读的帧各一行（它的哈希）。
- 测试图（1.8）：`systemcheck://scene/pattern[?seconds=N][&pattern=anim]` 在 Scene 页的全屏 CAMetalLayer 上显示一张
  固定的图（状态栏隐藏），N 秒内每个 drawable 都拷进这张图（默认 10 秒，0.5 到 600）。电脑上的脚本可以自己算出同一张
  图，和面板实际扫出的画面比较。格式 BGRA8Unorm（不是 sRGB，没有转换）；K40 移植版上 drawable 是 1125 x 2436（W x
  H），别的尺寸就按下面的公式在那个尺寸上算。像素 (x, y) 从左上角起、从 0 数，值为 (R, G, B)，alpha 255，按第一条
  符合的规则：
  1. 角标，32 x 32（x < 32 或 x >= W - 32，并且 y < 32 或 y >= H - 32）：左上 (255, 0, 0)，右上 (0, 255, 0)，左下
     (0, 0, 255)，右下 (255, 255, 255)。
  2. 1 像素的边框（x = 0、y = 0、x = W - 1 或 y = H - 1）：(255, 255, 255)。
  3. 按行：

     | 行 | 像素 |
     | --- | --- |
     | y < 32 | (0, 0, 0) |
     | 32 <= y < 432 | 彩条：i = floor(8x / W)，c = 7 - i；(255 * c 的第 1 位, 255 * c 的第 2 位, 255 * c 的第 0 位)：从左起白、黄、青、绿、品红、红、蓝、黑 |
     | 432 <= y < 1032 | 1 像素线的网格：x % 16 = 0 或 (y - 432) % 16 = 0 处 (255, 255, 255)，其余 (0, 0, 0) |
     | 1032 <= y < 1132 | 单像素棋盘格：x + y 为偶数处 (255, 255, 255)，其余 (0, 0, 0) |
     | 1132 <= y < 1532 | 渐变：v = floor(256x / W)，k = floor((y - 1132) / 100)；k = 0：(v, v, v)，1：(v, 0, 0)，2：(0, v, 0)，3：(0, 0, v) |
     | 1532 <= y < 1932 | 坐标：(x % 256, y % 256, floor(x / 256) + 16 * floor(y / 256)) |
     | 1932 <= y < 2132 | 帧计数 n：k = floor((y - 1932) / 50)，cell = floor(32x / W)，b = 32 位字的第 (31 - cell) 位（k = 0 和 2 用 n，k = 1 用 NOT n）：1 为 (255, 255, 255)，0 为 (0, 0, 0)；k = 3：(n % 256, n % 256, n % 256) |
     | y >= 2132 | (64, 128, 192) |

  静态图里 n 为 0。带 `pattern=anim` 时 n 是正在呈现的 drawable 的序号（从 0 起），每帧只有计数带变化。撕裂或只呈现
  了一部分的帧会出现两个不同的计数：k = 0 和 2 两带不一致，或 k = 1 不是 k = 0 的反码。日志给出尺寸、第 0 帧字节
  （每像素 B、G、R、A，每行 4W 字节）的 FNV-1a 64 哈希、第一个 drawable 提交的时刻，结束时给出呈现了多少个 drawable
  和计数的最后一个值。公式也写在 `scene.m`（`pattern_pixel`）里。
- **Flutter** 页（1.10）在 Flutter 引擎里跑 [Flutter Check](https://github.com/xiongnemo/ios-alioth-devtools#flutter-check)
  的检查（它的 `main.dart`，在 `flutter/` 里）。引擎（`Flutter.framework`）和 Dart 程序（`App.framework`：预先编译好的 Dart
  代码和它的着色器）放在 App 的 `Frameworks` 文件夹里，但主程序不链接它们：只有打开这一页、或者用 `systemcheck://flutter/run`
  时，这一页才加载引擎（`dlopen`）并启动它——启动 App 时不会，别的页也不会。启动之前，它像 Pixels 页和 Scene 页那样先拿 Metal
  设备（Metal 自己没有设备时注册移植的驱动）；拿不到就不启动引擎（没有 Metal 设备时引擎会直接停掉 App），结果记为
  `FAIL engine`。第一次打开这一页就开始跑；**Run again** 换一个新引擎重跑。各项检查：
  - `frames`：一个一直在动的画面跑 5 秒，用 Flutter 自己的 FrameTiming 算每秒帧数和光栅化时间（低于每秒 20 帧为 FAIL）
  - `tree`：屏幕上的控件树读回来（`RenderRepaintBoundary.toImage`）：条纹，右半边盖着 `BackdropFilter` 模糊
  - `shapes`、`layers`：矩形、圆、裁剪路径、线性渐变、半透明图层，画进离屏图片再逐点比对
  - `shader`：App 自己的片段着色器（`flutter/shaders/quarters.frag`，构建时由 impellerc 编译），四个象限四种颜色，看方向对不对
  - `blur`：高斯模糊的边缘是不是由暗到亮
  - `image`：像素做的小图放大画出来，再经过 PNG 编码、解码读回
  - `text`：中英文文字（系统字体）画出来，有深色笔画和抗锯齿的边

  结果显示在 Flutter 的页面上和它下面这一页自己的列表里，也写进 `Documents/fluttercheck.log`，格式和 Flutter Check 一样：
  一行 `run`，每项一行（`PASS` 或 `FAIL`、名字、细节，用制表符隔开），最后一行 `done`（`done<TAB>-<TAB>N pass, M fail`）。
  一项都跑不了时——没有 Metal 设备、App 里没有引擎、引擎没起来、或者它的 Dart 程序 30 秒内没有任何回应——由这一页自己写日志，
  其中一行名为 `engine`。把 App 带崩的那一项，在 App 退出的路上往日志里写一行 `CRASHED`；以后某次启动的第一次运行会再报一次
  `CRASHED`，但不再跑它（`done` 后面加上 `, K crashed`），别的项照样出结果，直到按 **Run again**——和 Pixels 页一样。正在跑
  哪一项记在 `Documents/fluttercheck.state` 里，每项开始前写好，所以 App 被外面结束时正在跑的那一项也同样记下。这里引擎的启动
  也算一项（`engine`）。

  在 K40 移植上（2026-12-25，build 72，kit 1.14 的内核）：一次启动里跑了三轮——打开这一页、`systemcheck://flutter/run`、
  点 **Run again**——每轮都是 8 项通过、0 项失败，每秒 117-121 帧，每轮都是新的引擎。同一版移植上 Flutter Check 也是 8 项通过
  （build 71 那次）。
- **IR** 页（build 73）经移植的驱动 `/dev/hakios-ir`（[hakios-alioth](https://github.com/xiongnemo/hakios-alioth) 的
  `bsd/dev/hakios.ir.c`，启动参数 `ir=N`）检查 K40 移植的红外 LED。这颗 LED 挂在一个 SPI 引擎（QUP wrapper 0 的
  serial engine 2）的数据线上，驱动把一帧变成 1.92 MHz 的比特流，用引擎自己的 DMA 发出去。`ir=1` 生成这个节点，只能探测
  和读状态（拒绝发帧），`ir=2` 还能发帧。没有这个启动参数时、以及在 iPhone 上，没有这个节点，每项都是 SKIP：
  “no /dev/hakios-ir (not the K40 port, or boot-arg ir= not set)”。ioctl 和结构体在 `ir.h` 里，照移植的
  `bsd/sys/hakios.ir.h`（`w25-ir` 分支）写成，用静态断言核对两个结构体的大小（2056 和 256 字节）和三个 ioctl 编号。

  **Run**（或 `systemcheck://ir/run`）打开节点，让驱动探测（PROBE）两次，再读它的状态（STATUS）。探测会投票打开时钟，
  读引擎、时钟的预设档位和 SMMU，再撤回引擎的时钟投票：不往引擎、引脚和 SMMU 写任何东西，也不发光。页面上逐项显示状态：
  step 和它的名字、固件和协议、FIFO 和 DMA 接口、时钟的预设档位和选中的档位与分频、时钟投票和 GPIO115-118 原来的值和之后
  的值、SMMU 的 match 寄存器、context 和路径。各项：
  - `ir.node`：`/dev/hakios-ir` 是字符设备，能以读写方式打开。节点在但打不开为 FAIL，其余各项为 SKIP。
  - `ir.probe`：两次探测都停在 step 1（`ok`），且 STATUS 有回应。别的 step 为 FAIL，并写出它的名字
    （`bus clock`、`protocol`、`dma`、`busy`、`rate`、`engine clock`、`smmu`、`stuck` 等）。
  - `ir.engine`：引擎的固件是 SPI（`firmware` 的 15:8 位为 1），而且它自己的 DMA 接口是开的（`dma_on`）：用 DMA 发帧
    要的就是这两样。
  - `ir.rate`：驱动选的时钟档位（`preset`、`engine_hz`）是它读到的档位之一（`source_hz`），而且 `engine_hz` 恰好等于
    `divider` x 1.92 MHz x `oversampling`，分频在 1 到 0xfff 之间。结果里也写出它是不是能整除的档位里最慢的一个
    （这是驱动的规则）。
  - `ir.restore`：时钟投票（GCC 0x52008）的第 12 位（serial engine 2 自己的时钟）恢复原样（`clock_vote_after` 对照
    `clock_vote`），GPIO115-118 也是原样（`pins_after` 对照 `pins`；发过帧以后，原来被借作别用的引脚也可以是驱动留下的
    静止状态）。wrapper 的 6-9 位由驱动打开并保持（触摸屏和蓝牙用的是同一个 wrapper），只报告，不判定。
  - `ir.smmu`：流 0x5a3 能穿过 SMMU：不经转换（整个 SMMU 旁路，或者别人的 match 寄存器让这个流不经转换通过），或者有一个
    空闲的 match 寄存器和一个空闲的 context 给驱动自己用（`smmu_slot`、`smmu_context`）；发过帧以后看它走的路径
    （`smmu_route`）。有 match 寄存器对这个流做转换或报错时为 FAIL：驱动不碰它，也不发帧。

  **Test flash**（左上角，或 `systemcheck://ir/flash`）不属于 Run。它发一帧——38 kHz，5000、5000、5000 µs：亮、灭、亮，
  约 15 ms——再读 STATUS。红外光肉眼看不见：用另一部手机的摄像头对着这部手机的顶边看。帧计数加 1、错误计数没有增加、驱动的
  `elapsed_us` 在 14,500 到 25,000 µs 之间，`ir.flash` 就通过。这一帧是 900 个 32 位字（28,790 个采样），按 1.92 MHz
  发要 15,000 µs；计时从 DMA 开始到驱动看到引擎空闲：比这短说明引擎跑快了或者提前停了。驱动在最后 2 ms 之前都在睡眠，所以
  允许最多 10 ms 的晚醒（驱动自己的上限是 65 ms）。`ir=1` 时驱动在碰任何硬件之前就用 `EPERM` 拒绝发帧：`ir.flash` 为
  SKIP，“frames need boot-arg ir=2”。别的错误为 FAIL，并写出 errno 和驱动的 step。

  结果显示在页面上，也写进 `Documents/ircheck.log`（追加），格式和 Flutter Check 一样：一行 `run`（Run 或 Test flash），
  若干行 `note` 记驱动的数值（每次探测的 step，然后逐项的状态），每项一行（`PASS`、`FAIL` 或 `SKIP`、名字、细节，用制表符
  隔开），最后一行 `done`（`done<TAB>-<TAB>N pass, M fail, K skipped`）。每行也写到控制台，以 `ircheck:` 开头。

  手机上的结果（2026-12-25，K40 移植，`ir=2`）：Test flash 按了 17 次，每次都 PASS，引擎耗时 15,036 到 15,046 µs（ioctl
  15.2 ms），用另一台手机的相机对着顶边看到了闪光；Run 6 项通过、0 失败、0 跳过，用的是移植默认的 `ir=2`（启动参数里没写
  `ir=`）：两次探测都停在 step 1（`ok`），固件 0x101（SPI），DMA 接口开着，DFS 档位 0 的 19.2 MHz / 10，时钟投票和引脚都恢复
  了原样，有空闲的 SMMU match 寄存器（10）和 context（9）。还没对电视试过。
- Sensors、Motion、GPS 只在自己的标签页在前台时才开传感器。
- 从电脑上驱动：`systemcheck://<gpu|metal|video|sensors|motion|gps|effects|pixels|scene|flutter|ir>[/run]` 切到那个
  标签页，带 `/run` 就开始测（Flutter 页第一次打开时自己开始，之后 `/run` 等于它的 Run again）。
  `systemcheck://ir/flash` 等于按 IR 页的 Test flash（一个 38 kHz 的帧，约 15 ms；发帧要启动参数 `ir=2`）。
  `systemcheck://metal/stress` 等于按 Metal 页的 Stress 按钮。`systemcheck://metal/skinning` 单独运行
  `metal.compute.skinning.frame`（可能让 GPU 卡死）。`systemcheck://scene/pattern` 是上面的
  测试图。`systemcheck://effects/photos` 往相册里加
  60 张编号的测试图。
  `systemcheck://effects/still?scene=NAME`（不带 `?scene` 就依次显示全部场景）把一个 Effects 场景定格显示——动画停在
  固定的位置，Metal 着色器停在固定的时间——画面稳定后打印 `effectscheck: still NAME ready`，再保持 2 秒
  （`&hold=秒数` 可以更长）。两个摄像头场景没有固定的画面，跳过。
- 记录：`Documents/gpucheck.log`、`metalcheck.log`、`gpscheck.log`、`effectscheck.log`、`pixelcheck.log`、
  `scene.log`、`fluttercheck.log`、`ircheck.log`（开了文件共享），以及 `/dev/console` 和 NSLog 里以 `gpucheck:`、
  `metalcheck:`、`videocheck:`、`gpscheck:`、`effectscheck:`、`pixelcheck:`、`scene:`、`fluttercheck:`、`ircheck:`
  开头的行。Flutter 页在控制台上的行是
  App 自己写的（引擎启动、开始一轮、Run again），各项结果在 `fluttercheck.log` 里。（它的 Dart 代码也经 Flutter 的日志输出
  结果，是 `flutter: fluttercheck: ...`；在 K40 移植上这些行到不了控制台。）GPS 的记录只有卫星数和精度，不写坐标。
- Metal 页或 Pixels 页注册了移植的驱动以后（对整个进程有效，撤不回来），GPU 页的 Metal 两项也会过，SpriteKit 改走 Metal。
  反过来，GPU 页先跑过 SKView / SCNView，SpriteKit、SceneKit 就定在 OpenGL ES 上，Metal 页跳过它们。
  要看普通应用拿到的结果，就重开 App、先跑 GPU 页。

包名 `com.anzupop.ios.systemcheck`；最低 iOS 15.0，iPhone，竖屏。用 Objective-C 和系统框架，每个标签页一个 `.m` 文件
（IR 页的驱动接口在 `ir.h` 里）；
Flutter 页另外带 Flutter 的引擎和它的 Dart 代码（`flutter/`）。

## 安装

从 [Releases](https://github.com/xiongnemo/ios-system-check/releases) 下载 `SystemCheck-<版本>.ipa`。它没有苹果签名。
在移植上有两种装法：

- 放进 kit 的 `assemble` 生成的包里的 `apps` 文件夹（就是有 `启动.bat` / `start.bat` 的那个文件夹）：每次启动时电脑通过局域网装到手机上；
- 在手机上打开「IPA 安装」（IPA Installer）App，填 IPA 的下载地址（或者在 Safari /「文件」里打开 `.ipa` →「共享」→「IPA 安装」）。

移植默认把 iOS 的数据放在内存里，手机上装的应用重启后就没了；放在 `apps` 文件夹里的每次启动都会重新装上。
没有在 iPhone 或 iPad 上试过。

Releases 里是最后一个打了标签的版本，`main` 上的测试可能更多。

## 编译

```sh
bash flutter/build.sh                                        # Flutter 页的两个框架（macOS、Xcode、Flutter）
./build.sh                                                   # macOS，用 Xcode（GitHub Actions 就是这么编的）
CC=xnu-clang SDK=$THEOS/sdks/iPhoneOS16.5.sdk ./build.sh     # 一个面向 iOS、用 ld64 链接的 clang，加一份 iPhoneOS SDK
```

产物是 `build/SystemCheck.ipa`。每次推送 GitHub Actions 都在 macOS 上编一次，IPA 作为那次运行的产物保存；打 `v<版本>`
标签时发布到 Releases，文件名 `SystemCheck-<版本>.ipa`。作者自己在 Windows 10 的 WSL 1（Debian）里编，用 hakios-alioth
的工具链（`source xnu-env.sh` 之后的 `xnu-clang`）和 Theos 的 iPhoneOS 16.5 SDK。

- `build.sh` 从 ios-alioth-devtools 的 v3 发布下载 `alioth-tests.metallib`（`METALLIB=文件` 用自己的）。
- PATH 上有 `ldid` 时，用 `Entitlements.plist` 做 ad hoc 签名（`com.apple.private.hid.client.event-monitor`，
  光线传感器的 HID 事件要它）；GitHub Actions 为此装上 ProcursusTeam 的 ldid（Homebrew 的 `ldid-procursus`）。
  没有 ldid 的话保留链接器给的签名，光线那一行改用移植的 `kern.hakios.als_millilux`。
- 链接 OpenGLES（移植只给链接了它的程序提供应用自己的 OpenGL ES）；Metal、MetalKit、SpriteKit、SceneKit、
  MetalPerformanceShaders、Photos 是弱链接。Accelerate（vImage）是 Pixels 页检查 MetalPerformanceShaders 的参考。
- 图标由 `mkicon.py` 生成（纯 Python）。
- 应用在手机上现编的 Metal 源码也在 GitHub Actions 里检查：`mslcheck.py` 把它们从 `.m` 文件里取出来，用 Xcode 的
  Metal 编译器按 iOS 16 逐个编译。
- Flutter 页的 `Flutter.framework` 和 `App.framework` 由 `flutter/build.sh` 生成：`flutter/` 是一个 Flutter 模块
  （`pubspec.yaml`、`lib/main.dart`、着色器），用 `flutter build ios-framework`（release）编到 `build/flutter/`，Flutter
  用 `flutter/.fvmrc` 写的版本（3.50.2）；GitHub Actions 克隆的就是这个版本。`build.sh` 把它们拷进 App 的 `Frameworks`
  （`FLUTTER_FRAMEWORKS=目录` 从别处取），去掉头文件，再像给主程序签名一样用 ldid 签。主程序不链接它们，只有一条指向
  `Frameworks` 的 rpath。没有这两个框架时（没有 macOS 或没有 Flutter，比如在 WSL 里编），App 照样编出来，Flutter 页会写
  `FAIL engine`（App 里没有 Flutter.framework）。两个框架不在 App 里、没签名、或者主程序链接了它们，GitHub Actions 的构建就失败。

## 许可

MIT（`LICENSE`）。测试视频是 ffmpeg 的 `testsrc2` 图案。Flutter 页的 Dart 代码（`flutter/lib/main.dart`）和着色器来自
[ios-alioth-devtools](https://github.com/xiongnemo/ios-alioth-devtools) 的 Flutter Check（MIT）。`SystemCheck.ipa` 里有
Flutter 的引擎和框架（`Flutter.framework`，以及编进 `App.framework` 的 Flutter Dart 框架），按 Flutter 的 BSD-3-Clause
许可和它自带的声明（App 里的 `Frameworks/App.framework/flutter_assets/NOTICES.Z`）。
