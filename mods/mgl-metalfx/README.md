# MGL MetalFX

Minecraft 26.1.2 的 Fabric 客户端模组。空间超分使用当前 GLFW OpenGL
上下文里的 MGL 原生接口。支持 MetalFX 空间超分的 Mac 可以让场景、光影和手持物
先以较低分辨率渲染，再放大到窗口的实际像素尺寸。GUI 和 HUD 随后以输出尺寸绘制。

## 构建和启用

1. 在仓库根目录用 JDK 25 和 Gradle 9.4 以上版本构建模组。

   ```sh
   gradle -p mods/mgl-metalfx --project-cache-dir build/mgl-metalfx-gradle build
   ```

   JAR 位于仓库的 `build/mgl-metalfx-mod/libs/`。把它放进目标实例的
   `mods/`，并让实例加载含 MetalFX 接口的 MGL 和配套 GLFW。

2. 默认关闭。要开启，在实例下创建 `config/mgl-metalfx.properties`。

   ```properties
   mode=spatial
   scale=0.75
   ```

   `scale` 的有效范围是 `0.5 <= scale < 1.0`，表示两个轴各自的渲染比例。
   `mode=off` 恢复原尺寸场景渲染。修改后重启游戏。

## 原生接口

接口见 [mgl_fx.h](../../MGL/include/mgl_fx.h)。用当前 GL 上下文的
proc-address 供应方查找两个符号，查询 ABI 1 的 `MGL_FX_CAP_SPATIAL`，
然后传入两个已分配的单采样、单层级 `GL_RGBA8` 二维纹理名称。
普通游戏画面通常使用 `MGL_FX_COLOR_PERCEPTUAL`。纹理里存储线性颜色时使用
`MGL_FX_COLOR_LINEAR`。返回 `MGL_FX_OK` 后可继续提交使用输出纹理的 GL 命令。

```sh
make test-metalfx build_dir=build/metalfx/runtime
```

[MetalFX 空间超分的纹理约束](https://developer.apple.com/documentation/metalfx/mtlfxspatialscaler?language=objc)
