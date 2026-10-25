# 文档索引

## 使用与测量

- [GPU 计时与帧统计](GPU_PROFILING.md)：开关、采样范围、统计口径和对照方法。
- 通用 GL benchmark 的使用、负载与正确性检查见工作区中的 `benchmark/README.md`。
- 本机诊断资料位于仓库旁的 `../mgl-diagnostics`，由该目录的 `README.md` 索引；不提交原始帧、游戏日志或机器配置。

## 历史记录

- [上游审查与移植记录](UPSTREAM_REVIEW.md)：2026-10-08 的来源、取舍与验证，保留审查价值。
- [GPU 与提交优化实验](history/gpu-experiments-2026-10.md)：保留实验方法、失败与未确认收益的结果。历史记录不代表当前默认开关或游戏性能。

统计完成的 GLFW swap、renderer swap cadence、GPU 区间和游戏 F3 使用不同口径，不能直接互换。编译与离线检查也不能证明实机游戏正确性。
