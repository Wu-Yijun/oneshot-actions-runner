# Codex CLI 在 IHEP Cluster 上的修复:

直接使用最新版 codex cli 和 gpt models 会在执行命令的时候失败, 因此需要替换为专门为该集群编译的版本.
*构建工作流见 [https://github.com/Wu-Yijun/oneshot-actions-runner](https://github.com/Wu-Yijun/oneshot-actions-runner/blob/main/.github/workflows/build-codex-gnu-linux.yml)*

> 当前构建版本:
> - **codex** & **codex-code-mode-host**: `UPSTREAM_VERSION`
> - **glibc**: 2.34

## Usage

[**点击下载替换程序和脚本**](DOWNLOAD_URL)

*建议先更新到同一版本, 再进行替换(本脚本只负责替换二进制程序, 不关心其它依赖)*

如果你是通过 pnpm/npm 安装的, 且路径中存在 node, 直接运行一键替换脚本:
```bash
./replace_codex_binaries.sh
```

如果你是直接安装的 codex cli 二进制程序(比如通过 `curl -fsSL https://chatgpt.com/codex/install.sh | sh`), 也可以运行一键替换脚本:
```bash
./replace_codex_binaries.sh
```

替换完成后, 应终止所有后台运行的程序和服务再启动新的 codex 程序:
```bash
pkill -9 -f codex
pkill -9 -f codex-code-mode-host
```

### 如果运行失败, 应手动替换二进制程序

- 如果是直接二进制安装的codex-cli, 替换这些路径下面的 `codex` 和 `codex-code-mode-host` 程序即可(下面的路径如果不存在则跳过):
    1. `which codex` 找到 codex 主程序 (二进制程序, 如果是 javascript 脚本应参考 pnpm/npm 安装方案)
    2. 位于 `~/.codex/packages/app-server-daemon/current/bin` 下
    3. 或者 `$CODEX_HOME/packages/app-server-daemon/current/bin` 下
- 通过 pnpm/npm 安装, 应先找到二进制位置:
    ```bash
    # 根据你的包管理器, 选择对应的命令:
    npm root -g  # /path/to/node/global/v11
    pnpm root -g # /path/to/pnpm-store/global/v11

    # 或者找到 codex 的路径前缀
    which codex # /path/to/node/bin or /path/to/your/loacl/codex/bin
    ```
    然后全局查找二进制程序:
    ```bash
    # 可以适当放大检索范围, 比如 /path/to/node/bin -> /path/to/node
    find /path/to/node -type f -name "codex" -executable -exec file -i {} + | grep "charset=binary"
    # results may be like
    # /home/pnpm-store/v11/links/@openai/codex/0.175.0-linux-x64/d714ef2483f6e6172d43bc3cfa6fc750949c3d4e8e1539348ade07d141b9dfa2/node_modules/@openai/codex/vendor/x86_64-unknown-linux-musl/bin/codex: application/x-pie-executable; charset=binary
    # /home/pnpm-store/v11/links/@openai/codex/0.174.0-linux-x64/01ebd595a5e384fc924c4579dfc55890ad6d383ae1be64ea9f383667e99d52a4/node_modules/@openai/codex/vendor/x86_64-unknown-linux-musl/bin/codex: application/x-pie-executable; charset=binary
    ```
    这就是你的 codex 二进制文件的真实路径, 选择最新版本的(示例中是 `0.175.0-linux-x64`), 把路径下的 codex 和 codex-code-mode-host 替换为我们提供的的.

## 我们构建的版本为什么可以正常工作

新版 codex-cli 的 code_mode_host 内部嵌入了 **V8 JavaScript 隔离沙箱** 来执行 Code-Mode 代码调用。
- V8 引擎在 Linux 64 位系统上初始化时，为了实现指针压缩和 WebAssembly 内存越界保护，会直接向内核调用 `mmap(..., PROT_NONE)` 一次性预保留至少 128 GB ~ 1 TB 的虚拟地址空间（这只是虚拟地址占位，不消耗实际物理内存）。
- 集群将用户的 `ulimit -v`（Virtual Memory）限制在了 `100000000 KB`（约 95.3 GB），刚好卡在 V8 预留的 128 GB 门槛之下！
- 因此，每次 `code_mode_host` 启动并初始化 V8 引擎时，mmap 申请虚拟地址空间立刻被内核拒绝，V8 直接触发 `Fatal process out of memory / SIGTRAP` 崩溃退出（耗时 ~218ms），上层读 `gRPC HTTP/2` 流时便报出 `h2 protocol error / BrokenPipe`。


因此, 独立构建的版本添加了一系列 flag 以限制 V8 的默认行为, 保证内存申请小于 100GB, code-mode程序不再崩溃.
此外, 构建时还使用了低版本的 linux 环境, 以保证 glibc 版本为 2.34 以适应集群 AlmaLinux 9 的环境.
