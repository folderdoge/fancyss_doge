#!/usr/bin/env bash
# 从上游源码交叉编译 udp2raw（hnd = armv7，hnd_v8 = aarch64），产物输出到当前目录。
# 需要：curl、tar、xz。zig 0.13.0 自动下载到临时目录。
set -e
TAG=20230206.0
ZIG_VER=0.13.0
WORK=$(mktemp -d)
OUT=$(pwd)
trap 'rm -rf "${WORK}"' EXIT

cd "${WORK}"
curl -sSL -o src.tar.gz "https://github.com/wangyu-/udp2raw/archive/refs/tags/${TAG}.tar.gz"
curl -sSL -o zig.tar.xz "https://ziglang.org/download/${ZIG_VER}/zig-linux-x86_64-${ZIG_VER}.tar.xz"
tar xzf src.tar.gz
tar xJf zig.tar.xz
Z="${WORK}/zig-linux-x86_64-${ZIG_VER}/zig"

cd "udp2raw-${TAG}"
echo 'const char *gitversion = "e5ecd33ec4c25d499a14213a5d1dbd5d21e0dd63";' > git_version.h
# libc++ 下 bind 会解析成 std::bind，改成全局的 ::bind
sed -i 's/if (bind(/if (::bind(/' network.cpp server.cpp
# 客户端信号 watcher 声明在 if 块里，块结束后成了悬空指针（clang 编译后收到 SIGTERM 不退出），改成 static
sed -i 's/^        ev_signal signal_watcher_/        static ev_signal signal_watcher_/' main.cpp

SRC="main.cpp lib/md5.cpp lib/pbkdf2-sha1.cpp lib/pbkdf2-sha256.cpp encrypt.cpp log.cpp network.cpp common.cpp connection.cpp misc.cpp fd_manager.cpp client.cpp server.cpp lib/aes_faster_c/aes.cpp lib/aes_faster_c/wrapper.cpp my_ev.cpp"
FLAGS="-std=c++11 -Wno-unused-variable -Wno-unused-parameter -Wno-missing-field-initializers -I. -isystem libev -static -O2 -s -lpthread -lrt"

"${Z}" c++ -target arm-linux-musleabi -mcpu=cortex_a7 -o "${OUT}/udp2raw_hnd" ${SRC} ${FLAGS}
"${Z}" c++ -target aarch64-linux-musl -o "${OUT}/udp2raw_hnd_v8" ${SRC} ${FLAGS}
md5sum "${OUT}/udp2raw_hnd" "${OUT}/udp2raw_hnd_v8"
