# GL 路径 benchmark

`mgl_benchmark.c` 用固定的通用 GL 操作组合测渲染器。用例选择参考实际
Minecraft 客户端及 Sodium / Iris 的 GL 使用情况，不录制或重放游戏，也不把
shader 名称、资源编号、Minecraft 顶点布局写入 renderer。

## 构建与运行

```sh
make bench
build/mgl_benchmark --list
build/mgl_benchmark --quick                  # 全用例正确性与运行检查，不能据此判断性能收益
build/mgl_benchmark --case resources-change
build/mgl_benchmark --case depth-write --draws 256 --size 1024 --samples 9 --batches 16
```

默认每项至少预热 **3 秒**、测量 **10 秒**，测量分为 7 个 sample。
完整 42 项至少需要约 9 分 6 秒，初始化、校验和完整 chunk 的取整会增加实际时间。
`--seconds` 是每个用例的总测量时长，`--warmup-seconds` 是每个用例的最低预热时长。
时长与负载规模独立；`--quick` 同时减小规模并取消最低时长，只用于运行检查。

微基准默认 `draws=128 calls=10000 size=256 batches=8 warmup=4`。
`--calls` 控制 API 与 empty-draw 的操作组数，`--draws` 控制每批的绘制／操作数。
`--warmup` 控制每个预热 chunk 的批数；`--batches` 控制每个测量 chunk 的批数。
`--size` 为正方形离屏目标的边长，至少为 4。自定义参数放在 `--quick` 后覆盖。

`--visible` 打开预览窗口，标题显示当前用例和阶段。预览在校验、预热后、sample
之间更新，在计时外 blit + swap 并等待完成，避免这部分提交进入测量区间。
API-only 和 buffer-upload 用例没有可显示的场景；`scene-*` 显示冷暖光色面板、
浮雕网格与叠加光带。光色随 batch 缓慢变化，预览是采样之间的结果快照，
不是持续刷新或按真实时间驱动的动画。
窗口关闭会取消测试。默认隐藏窗口，`present` 用例本身包含计时内的 swap；隐藏窗口
吞吐不等于实际屏幕呈现帧率。正式 A/B 保持相同的预览设置。

```sh
# 看组合负载，预览窗口会自动在测试结束后关闭
build/mgl_benchmark --visible --case scene-mixed
# 延长单项测量，不改变每帧负载
build/mgl_benchmark --case scene-fill --warmup-seconds 5 --seconds 30
```

同一源文件可以使用系统 Apple OpenGL：

```sh
make bench-system                          # 默认使用 Homebrew 原生 GLFW
# 或指定已有的原生 GLFW 安装，目录应包含 include/GLFW 和 lib/libglfw.dylib：
make bench-system system_glfw_prefix=/path/to/native-glfw
build/mgl_benchmark_system --quick
```

系统版本必须链接原生 GLFW，不能用仓库中接管 GL context 的 MGL GLFW。
运行系统版本时不要设置指向 MGL build 的 `DYLD_LIBRARY_PATH`。
Apple OpenGL 4.1 没有 buffer storage / DSA / compute 时，相应用例输出 SKIP；
这不是性能结果，也不是使用替代路径完成了测试。

## 计时口径

每个用例独立创建资源、编译并链接 shader、校验输出、预热，再测多个 sample。
每个 chunk 连续执行 `batches` 批，每批末尾 `glFlush`，记录提交返回的时间，再
`glFinish` 记录完成时间。固定 chunk 大小使积压工作有界；它是测量的提交／排空边界，
不是每次 draw 都同步。

每个 sample 重复完整 chunk，直到累计完成耗时至少达到 `seconds / samples`。
结果按该 sample 的实际操作数归一化；总体吞吐用所有 sample 的总操作数除以总完成
耗时。日志输出实际 `warmup_s`、`measured_s`、chunk 数和操作数，可以直接核对时长。
事件处理、预览、参考颜色计算和读回校验位于计时区间外。

结果均除以相应的逻辑操作数：

- `submit_us/单位`：各 chunk 调用开始到 batch flush 返回的 CPU 墙钟耗时之和，
  包含 GL 调用、CPU 编码、隐式同步和背压。不是纯 CPU 运算时间。
- `completed_us/单位`：同样的工作加最后等待 GPU 完成的墙钟耗时。
  不是纯 GPU 执行时间。
- 上述两个值输出 sample 中位数；`sample_p95` 是 sample 平均耗时的经验 P95，
  不是逐帧 P95。`throughput` 用总操作数 / 总 completed 秒数计算。
- upload 同时报告 completed MiB/s；1 MiB = 1024×1024 bytes。此值按 API 请求字节数计算；没有中间消费者的覆盖写入可被驱动合并，因此不代表实际总线带宽。
- multi-draw 每个 GL 调用发出 4 个 draw，结果按逻辑 draw 数归一化；
  instanced 每个操作是包含 4 个 instance 的一次 draw。其他多 pass 用例按完整
  操作链归一化，不能把它们的单位耗时直接与一次 draw 相比。`present` 每批执行 draws 条操作链，最后 blit + swap 一次，结果按操作链摊销，并非每次操作各 swap 一次。

`--query-span` 在正常计时结束后额外运行一批串行 timer query。输出明确命名为
`serialized_query_span_ms`。当前 MGL 的 query 在 begin/end 提交并等待、采样设备
时间戳，因此区间包含 CPU 发命令、提交、调度和等待的影响，不能称为纯 GPU 时间。
此诊断不计入正常吞吐结果。需要细分 GPU 工作时另用已有的 GPU profiler。

性能对照固定同一用例、参数与 renderer 配置，关闭 profiling、trace、capture 和
copy verification，并交错运行 A/B/B/A。程序会输出主要 MGL 开关的环境变量值；
unset 表示由 renderer 默认值决定，argument buffers 默认自动选择。
部分诊断开关（如 `MGL_VERIFY_VBO_STALE`）按环境变量是否存在判断；
设置为 `0` 仍会启用。正式测量应删除 trace、capture、verification 环境变量，
只对确认解析数值的开关使用 `=0`。
无 scissor 的 `glClear` 在没有任何实际 pending clear 时跳过 immediate
materialization，避免创建空的 Load/Store pass。检查覆盖当前 framebuffer 的全部
color、depth、stencil pending，保留此前已经排队的清除；不会仅按本次请求或当前
写入 mask 过滤旧 pending。`clear-masked` 用于验证这一空操作边界。

颜色副本的写入追踪遵守 Metal 对应 color slot 的有效写入 mask：全部颜色通道
关闭的 draw 不会使颜色 sampled copy 失效；任一通道可写时仍更新版本。clear、
blit、upload 和 depth 写入保持独立语义。`color-masked` 用于验证无颜色写入的 draw；
`clear-masked` 对 color 与 depth 写入都关闭 mask 后执行 clear，再真实采样源图，用于
验证被 mask 屏蔽的 clear 不改变颜色。两者的 sampled-copy 计数变化都不代表已确认游戏帧率收益；
`clear-masked` 的 consumer draw 是正常采样工作，不是 GPU 吞吐测试。

小 sample 中固定的提交和排空成本很显著，应通过增加 draws / batches 并检查规模
变化确认结果。微基准改善不能直接换算成 Minecraft F3 帧率。

普通 VS／FS uniform 的直接绑定会优先把 CPU 私有数据用 `set*Bytes` 保存到
command buffer，省去不参与该次 draw 的 Metal buffer 分配和上传。该路径只用于
满足反射尺寸、CPU 数据范围和 4 KiB 上限的普通 uniform；UBO、SSBO、compute、
argument buffer 与 struct packing 保持各自的资源路径。每次 draw 的值仍独立保存，
不改变绘制规模。`scene-cpu` 和 `uniform-change` 可用于观察这类更新的开销。

`MGL_SPARSE_VERTEX_SIGNATURE` 现在默认开启：PSO 缓存键只读取 vertex descriptor
实际配置的属性与 buffer layout 槽位，避免为未使用槽位创建 Metal 描述符对象。
槽位 mask 和已配置槽位的全部布局字段仍参与签名，不改变绘制工作量。
设置 `MGL_SPARSE_VERTEX_SIGNATURE=0` 可回到完整槽位签名；Java 可用
`-DMGL_SPARSE_VERTEX_SIGNATURE=0`。Early pipeline cache、descriptor reuse、
资源 binding plan 等仍是各自独立的实验，不会随这个默认值一同开启。
日志新增输出这些开关；`<unset; renderer default>` 在此开关上表示开启。
比较两个签名路径时使用相同二进制，按 A/B/B/A 交错设置该开关，并关闭 profiling
和 trace。此前游戏测量未确认该实验的 F3 收益；新的合成负载结果不能代替游戏验证。

`MGL_EARLY_SAMPLE_PREFLIGHT` 默认开启：需要切换 framebuffer 时，先为实际采样的
资源准备上传及颜色／深度副本，再打开目标 render encoder，减少因 copy 立即关闭并
重开目标编码器的情况。必要的 copy、写入版本检查和 draw 前的最终资源检查仍然执行；
parallel encoder 保留原有准备流程。设置 `MGL_EARLY_SAMPLE_PREFLIGHT=0` 可回退，
Java 对应 `-DMGL_EARLY_SAMPLE_PREFLIGHT=0`。此项与 early pipeline cache 是两个开关。

短 GPU pass 诊断可设置 `MGL_GPU_PROFILE=1 MGL_GPU_PROFILE_INTERVAL=1`，避免隐藏
窗口的 swap 计数停在默认采样间隔之外。这个配置会采样所有 swap bucket，可能明显
扰动工作负载，只用于确认 pass 顺序和数量；正式 A/B 设置 `MGL_GPU_PROFILE=0`。

## 大负载组合

微基准用于隔离操作成本，下面四组用于施加不同的压力。预设是可调的合成负载，
不声称匹配 Minecraft 的调用比例，也不保证某一组在所有设备上都只受指定阶段限制。

| 用例 | 正方形目标 | 每合成帧几何 draw | 每 draw 三角形 | 主绘制每片元采样 | 纹理 | 其他 |
|---|---:|---:|---:|---:|---|---|
| `scene-cpu` | 512×512 | 4096 | 2 | 4 | 8×512² RGBA8 | 32×32 发光面板分区，逐 draw 更新矩阵、光色参数及绑定 |
| `scene-geometry` | 1024×1024 | 256 | 2048 | 4 | 8×512² RGBA8 | 每帧 524288 个三角形，16×16 分区，Z 向浮雕和分面光色 |
| `scene-fill` | 1024×1024 | 16 | 2 | 32 | 8×1024² RGBA8 | 冷暖光带，全屏 16 层加法混合，每层参与最终结果 |
| `scene-mixed` | 1024×1024 | 1024 | 128 | 16 | 8×1024² RGBA8 | 浮雕面板、深度测试、4 层几何覆盖，之后 3 个全屏色调处理 pass |

8 张纹理使用确定的高熵像素数据，并由 shader 实际采样。外观增加了面板斜边、
青蓝与暖铜色、局部亮带和分面明暗；每次纹理采样对最终 RGB 的权重保持为正。
geometry / mixed 的顶点仅改变 Z，不缩小 XY 面积，也不裁掉三角形；覆盖同一分区的
后续层逐层靠近相机，保持深度测试通过。fill 没有 discard 或透明区域，贡献按层数缩小，
在 RGBA8 中累加并校验；混合使被覆盖的层仍然影响输出。几何分区控制投影面积，
避免把增加 CPU draw 数意外变成数千次全屏覆盖。mixed 的每个后处理 pass 仍读取
整张前一 pass 的颜色，增加轻微的逐通道色调变换，并写入另一张 RGBA8 目标。
这些视觉变化保留原有 draws、三角形、覆盖面积、纹理读取数和 pass 数，额外增加
逐 draw 的光色 uniform 更新、shader 运算及真实 Z 起伏。

默认每帧工作量如下，纹理读取数按提交的覆盖面积和 shader 读取指令计算：

| 用例 | 总 draw | 总三角形（含后处理） | 主绘制覆盖 | 主绘制 + 后处理纹理读取 |
|---|---:|---:|---:|---:|
| `scene-cpu` | 4096 | 8192 | 4× | 4194304 + 0 |
| `scene-geometry` | 256 | 524288 | 1× | 4194304 + 0 |
| `scene-fill` | 16 | 32 | 16× | 536870912 + 0 |
| `scene-mixed` | 1027 | 131078 | 4× | 67108864 + 3145728 |

日志的 `nominal_main_coverage` 和 `nominal_texture_reads/frame` 是上述理论数，
不是硬件计数器；它们不包含辅助片元，不代表 cache miss 或显存传输量。
自定义不整除的 tiles / size 还会有像素栅格取整。每组在计时前后各校验连续两批，
每批检查四个已绘制分区的两个内部位置（小配置可能重复分区），CPU 参考包含全部
纹理读取、光色、逐层混合与逐 pass 的 RGBA8 量化。
这些用例的一个 batch 是一个合成帧，输出按 `frame` 归一化；不是 Minecraft FPS。
由于增加了光色运算、uniform 更新和后处理色调变换，本版 scene 成绩不能与旧版
纯纹理网格直接比较；A/B 必须使用相同 benchmark 源码及参数。

可分别改变压力维度：

- `--draws`：每帧 draw 数；`--mesh-grid N`：每 draw 使用 N×N 网格、2N² 个三角形。
- `--size`：目标边长；`--texture-size`：每张材料纹理的边长。
- `--taps N`：主 shader 每个片元读取 4N 次纹理，范围 1..64。
- `--tiles N`：把几何划入 N×N 个分区，保持每区至少 4×4 像素。
- `--passes N`：`scene-mixed` 的总 pass 数，包含几何 pass。

预设只填充未显式指定的参数。`--quick` 覆盖成轻量配置，所以检查完整预设应使用
`--seconds 0 --warmup-seconds 0 --samples 1 --batches 1 --warmup 1` 来缩短时长，
而不是 `--quick`。程序输出实际三角形数、纹理尺寸和采样次数，方便核对运行参数。

## 用例

| 用例 | 操作与覆盖 |
|---|---|
| `api-*`, `empty-draw` | 冗余绑定、depth 状态切换、uniform setter、查询、零顶点 draw；API 组本身有单独标签，不伪装成绘制吞吐 |
| `draw-arrays`, `draw-indexed`, `draw-instanced`, `multi-basevertex` | array / indexed / instanced / CPU multi-draw；indexed 使用非零 index offset 与 base vertex，instance / multi 覆盖四个不同屏幕区域 |
| `draw-flush`, `pipeline-draw` | 每 draw flush；不同 fragment shader 的 program + FBO 切换后实际绘制 |
| `uniform-same`, `uniform-change` | 重复相同值与变化值，再 draw 消费 uniform |
| `resources-same`, `resources-change` | 每 draw 绑定相同／变化的四组 texture + sampler，shader 真正读取所有四个 sampler 及一个 UBO |
| `ubo-range`, `ubo-update`, `map-range` | UBO 非零对齐 offset 切换、subdata 更新、map/unmap 更新后 draw |
| `persistent-flush`, `persistent-coherent`, `persistent-dsa` | 三份 buffer 轮转；持续映射写入，分别 explicit flush / coherent / named DSA flush，再 range bind + draw；复用前等待 fence |
| `buffer-copy` | staging 更新 → copy buffer subrange → UBO range → draw |
| `texture-upload`, `buffer-upload` | 每次 4 MiB / 1 MiB 上传，包含 batch flush；读取内容在计时外校验 |
| `texel-1k`, `texel-56k` | R32I texel buffer，1024 / 57344 texel；非零且变化的索引遍历 buffer 范围 |
| `color-reuse`, `color-write`, `color-masked`, `clear-masked`, `depth-write` | 一次写入重复采样，对照反复 write → sample；`color-masked` 在已采样的源图上做非零 draw 并关闭所有颜色通道，`clear-masked` 同时关闭 color/depth mask 后 clear；两者随后再次采样，期望颜色保持 `.25,.5,.75`；深度每批变化，检测陈旧采样副本 |
| `color-blit`, `depth-blit` | write → blit 到另一个 attachment → sample |
| `mrt-write`, `mip-write` | 两个 color attachment 同时写入并采样；写入后生成 mipmap，再明确读取 mip 2 |
| `compute-draw` | compute 写 SSBO → memory barrier → fragment 读取 SSBO |
| `mixed`, `present` | 写 color/depth → 真正采样四个资源与 UBO → alpha blend；present 再 blit 到窗口并 swap |

每个绘制用例在计时前后校验连续两批输出，变化用例使用不同输入；实例与 multi-draw
分别读取四个区域。纹理上传检查完整回读字节并检查采样结果，buffer 上传检查已修改
的范围。GL error、编译、链接、FBO、映射或输出错误不会作为性能 PASS；程序返回非零。
微基准使用简单颜色检查数据流；scene 用例使用网格、高熵纹理、多次采样和光色运算
来施加负载，并计算多个位置的参考像素。这些组合不复现游戏 shader 的具体指令分布。

## 用例选择依据

检查的是本机已有的 Minecraft 26.1.2 客户端、Sodium 0.9.1、Iris 1.11.2：

- `GlCommandEncoder`：indexed / instanced base vertex、UBO range、sampler、texel buffer。
- `DirectStateAccess.Core / Emulated`：buffer storage、mapped range flush、copy、FBO blit。
- Sodium `ImmediateDrawCommandList`：`nglMultiDrawElementsBaseVertex`；
  `ImmediateCommandList`：map/unmap/flush、copy、fence。
- Iris `IrisRenderSystem` 及其 DSA 实现：sampler、uniform、buffer storage、compute、barrier、draw buffers、generate mipmap 等入口。
- 历史真实游戏 trace `mgl-trace-17730.log` 的首尾各 4 MiB 中，确认了
  `BufferStorage`、`FlushMappedNamedRange` 和 `RT_SAMPLE_COPY_UPDATED` 事件。

前四项是客户端字节码中的方法引用，证明存在这些路径，不证明每条路径在某个场景
执行过。最后一项是运行记录，采样次数不是整场运行的 GL 调用频率。用例参数是可调
的合成负载，未声称匹配游戏调用比例，也未据此给热点排序。57344 texel 是此前游戏中
观察过的规模；小规模用例用于比较大小影响。

可使用仓库脚本重复检查自己的客户端与日志，不需要反编译器，也不修改游戏：

```sh
python3 scripts/inspect_gl_workloads.py \
  --jar /path/to/client.jar --jar /path/to/sodium.jar --jar /path/to/iris.jar \
  --trace /path/to/mgl-trace.log
```

脚本解析 class constant pool 中真正指向 `org/lwjgl/opengl/` 的 Methodref，报告调用方
class；trace 默认只读首尾各 4 MiB，避免扫描数 GiB 日志。它不是 GL recorder。
