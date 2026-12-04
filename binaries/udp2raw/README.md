# udp2raw

WG 线路「udp2raw 伪装」用的客户端（doge.14-beta.28 起），打包进 `fancyss/bin-hnd/udp2raw`、`fancyss/bin-hnd_v8/udp2raw`。

- 上游：https://github.com/wangyu-/udp2raw ，tag `20230206.0`（git e5ecd33ec4），MIT 协议
- 上游 release 没有 aarch64 预编译，所以两个平台都从源码用 zig 0.13.0 交叉编译成 musl 静态程序，见 `build.sh`
- 源码改了两处，都是上游 bug，不改行为：
  1. `network.cpp` 两处、`server.cpp` 一处的 `bind(` 改成 `::bind(`。上游代码 `using namespace std`，换成 libc++ 后 `bind` 会被解析成 `std::bind`，编译不过
  2. `main.cpp` 客户端模式的 3 个 `ev_signal` 改成 `static`。上游把它们声明在 `if` 块里，块结束后 libev 还拿着悬空指针；gcc 编的官方版碰巧能用，clang 编译后栈被复用，收到 SIGTERM 不退出（实测）

| 文件 | 平台 | md5 |
|---|---|---|
| `fancyss/bin-hnd/udp2raw` | 32 位 ARM（armv7，`-mcpu=cortex_a7`） | ed37da0e124761120315527babb4bcad |
| `fancyss/bin-hnd_v8/udp2raw` | aarch64 | 10dbda45e7ccc5826e3071336ebfd89f |

32 位用 `generic+v7a` 链接时缺 `__atomic_load_4`，改用 `cortex_a7`（hnd 平台的 Cortex-A7 / A53 都支持）。
