// IEC 的 `python3` 命令：在 fork 出的子进程里把随包的 CPython 当普通 CLI 起起来。
//
// 为什么需要这个垫片：
//
// 设备禁止 execve，命令只能由 IEC 在 fork 出的子进程里 dlopen。应用进程本身
// 已经用 C API 初始化过**同一个**解释器（`Python` / `RunCode` 工具都走它），
// 子进程继承的是那套运行时的"半条命"状态；此时直接再调 `Py_BytesMain` 会在
// `pyinit_core_reconfigure` 里挂掉。所以先 `PyOS_AfterFork_Child()` 重置锁、
// `Py_FinalizeEx()` 丢掉继承来的状态，再按普通命令行解释器起一遍。
//
// 参考项目（bettersh/guncat）里的 `libpycmd.so` 只有 16 KB，是个连
// `/data/storage/el2/base/files/py-runner.sock` 的 socket 客户端桩——那个
// runner 服务本应用没有，所以 shell 里的 `python3` 必然 127。这个文件替掉它。

#include <stdlib.h>

extern int Py_IsInitialized(void);
extern void PyOS_AfterFork_Child(void);
extern int Py_FinalizeEx(void);
extern int Py_BytesMain(int argc, char **argv);

__attribute__((visibility("default"))) int iec_python_main(int argc, char **argv) {
    // 父进程是懒初始化的：只要用过 Python 工具，子进程就继承了一个活着的解释器。
    if (Py_IsInitialized()) {
        PyOS_AfterFork_Child();
        Py_FinalizeEx();
    }

    // 同一条懒初始化路径的后果：父进程还没动过 Python 时，`PYTHONPATH` 也还没进
    // 环境。宿主在 init() 里总会写 `MINK_NATIVE_PYTHON_STDLIB`（标准库 zip +
    // 三方包 + C 扩展目录），用它兜底。
    if (getenv("PYTHONPATH") == NULL) {
        const char *stdlib = getenv("MINK_NATIVE_PYTHON_STDLIB");
        if (stdlib != NULL) {
            setenv("PYTHONPATH", stdlib, 1);
        }
    }
    // 标准库在 zip 里，写不了 .pyc；显式关掉，别在只读路径上试。
    setenv("PYTHONDONTWRITEBYTECODE", "1", 0);

    return Py_BytesMain(argc, argv);
}
