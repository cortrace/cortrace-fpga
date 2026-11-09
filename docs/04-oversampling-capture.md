# 过采样采集：数据和时钟同沿、时钟较低的目标
日期：2026-11-09
状态：RTL 和仿真通过；尚未综合，没有上板
默认的 IDDR 前端仍在，两条路径在同一个比特流里，运行时用 CSR 切换，不用重烧。
---
## 1. 为什么需要
IDDR 在 TRACECLK 的沿上采样。目标的数据和时钟同时跳变时，采样点落在跳变带里。
IDELAY 最多推迟 2.4 ns，MMCM 的相位范围约 ±4.5 ns，并且 MMCM 的输入时钟不能低于 10 MHz。
S32K358 开发板的 trace 脚是标准加脚，时钟最高 25 MHz，在示波器上数据和时钟同时变化，
时钟 12 MHz 时半个位宽是 41.7 ns，这些旋钮都够不到。

## 2. 做法
```
TRACECLK ─IBUF─► 2 级同步(200 MHz) ─► 边沿检测 ─► 死区 ─► 延迟 dly 个周期 ─┐
TRACED[3:0] ─IBUF─IDELAY─► 2 级同步 ─► 历史 3 拍 ─► (可选多数表决) ─► 取样 ◄┘
                                                      上升沿后的半字节 ─► 低 4 位
                                                      下降沿后的半字节 ─► 高 4 位
```
- 5 根线都由 `ref_200m`（200 MHz）采样，每个 TRACECLK 沿之后过 `dly+1` 个周期取一次半字节。
  `dly` 要落在数据已经稳定、下一个沿还没到的地方。
- 一个字节是 `{下降沿后的半字节, 上升沿后的半字节}`，和 IDDR 路径交给后级的 `{trace_b, trace_a}` 相同，
  主机的相位搜索（奇偶、高低半字节顺序）不用改。
- 死区 `blank`：被接受的沿之后 `blank` 个周期内的沿（慢边沿上的振铃）被忽略并计数。
- 多数表决：取连续三拍的按位多数，去掉只占一拍的数据毛刺。
- 能用的范围：半个位宽的周期数要大于 `dly + 2`，即引脚时钟低于约 200 MHz / (2 × (dly + 2))，
  实际上约 25 MHz 以下。更快的时钟继续用 IDDR 路径。
- 引脚时钟的两个半周期（200 MHz 周期数）一直在测量，不管有没有启用，读回就能算出频率和占空比。

## 3. 寄存器
| CSR | 作用 |
|---|---|
| 0x18 | bit0 打开过采样，bit1 多数表决；上电 0 |
| 0x19 | 取样点，沿后的周期数 0..31；上电 5 |
| 0x1A | 死区周期数 0..31；上电 3 |
| 0x1B | 任意写：清状态（间隔、拒绝计数） |

读回（:5001）：`0xFF9A` FEATURES2（bit0 过采样）；`0xFF9B/9C` 上升到下降、下降到上升的间隔（周期，255 表示饱和）；
`0xFF9D/9E` 被死区拒绝的沿数；`0xFF9F/A0` 产生的字节数；`0xFFA1` 设置；`0xFFA2/A3` 取样点和死区。

切换后要 re-arm，让主机重新搜索相位。

## 4. 主机
```
cortrace fpga ctrl oversample on --dly 5 --blank 3 [--vote]
cortrace fpga ctrl oversample status        # 设置、引脚时钟、拒绝的沿数
cortrace fpga ctrl oversample off
cortrace fpga ctrl calibrate --elf fw.elf --mode auto
```
`calibrate --mode auto` 先扫 IDELAY（或 MMCM 相位），找不到干净窗口且比特流带过采样时，
自动切到过采样扫取样点，结果记录 `mode: oversample`。目标的 ETM ID 寄存器不是 H743 的时，
用 `--decode-args` 传给 `cortrace-decode`。

## 5. 仿真
`sim/tb/tb_oversample.v`：6、12、20 MHz 的边沿对齐目标字节全对；占空比 30% 时两个间隔分别测出；
时钟振铃被拒绝并计数；单拍数据毛刺在不开表决时出错、开表决后全对；时钟停止后没有多余字节、间隔饱和、恢复后继续；
中途开关；清状态；取样点 31。
`sim/tb/tb_capture_mux.v`：整个 `trace_capture_a7` 里两条路径来回切换四次，过采样字节每次都对，没有 X。

## 6. 板上
见 cortrace 的 `docs/06-s32k3xx.md` 第 11 节。
