r"""
事件循环工厂（Windows 专用修复）。
【为什么单独一个模块】
uvicorn 的 `loop` 参数支持三种写法：

    1. 内置名         "asyncio" / "uvloop" / "auto"
    2. 字符串导入     "模块:属性"
    3. 可调用对象     直接传函数

第 1 种在 Windows + reload 下会拿到 SelectorEventLoop（详见下方说明）；
第 3 种需要被 pickle 送到 reload 子进程，对模块上下文敏感；
第 2 种最稳：字符串与模块无关，子进程按名字重新导入即可。

所以把工厂放在这里，run.py 里写 `loop="app.loop_factory:proactor_loop_factory"`。

===============================================================================
问题：Windows 上后端跑一段时间闪退，日志是
------------------------------------------------------------------------------
    ValueError: too many file descriptors in select()
    File "...\selectors.py", line 305, in _select
        r, w, x = select.select(r, w, w, timeout)

根因
----
uvicorn 0.38 的 loops/asyncio.py：

    def asyncio_loop_factory(use_subprocess: bool = False):
        if sys.platform == "win32" and not use_subprocess:
            return asyncio.ProactorEventLoop    # 主进程 -> IOCP，无上限
        return asyncio.SelectorEventLoop        # 子进程 -> select()，上限 512

`reload=True` 会让 use_subprocess=True，于是拿到 SelectorEventLoop，
底层就是 Windows 的 select()。Winsock 的 select() 受 FD_SETSIZE 限制，
最多 512 个句柄，超出直接抛 ValueError，子进程崩溃 → 整站闪退。

本项目同时托管 45 万张图的静态文件 + CDN 同步 + 机器人上传，
并发连接很容易破 512。

为什么不能只设事件循环策略
--------------------------
试过 `asyncio.set_event_loop_policy(WindowsProactorEventLoopPolicy())`，无效。
uvicorn 走的是：

    asyncio_run(self.serve(...), loop_factory=self.config.get_loop_factory())

loop_factory 直接交给 `asyncio.Runner(loop_factory=...)`，
Runner 用它构造循环，**完全绕过事件循环策略**。
"""
from __future__ import annotations

import asyncio
import sys


def proactor_loop_factory(
    use_subprocess: bool = False,
) -> asyncio.AbstractEventLoop:
    """返回基于 IOCP 的 ProactorEventLoop（无句柄上限）。

    Args:
        use_subprocess: uvicorn 传入，表示当前是否为 reload/workers 子进程。
            **这里故意忽略它** —— uvicorn 内置工厂正是在 use_subprocess=True
            时退回 SelectorEventLoop，而那正是要避免的。

    Returns:
        Windows 上是 ProactorEventLoop；其它平台用默认循环。
    """
    if sys.platform == "win32":
        return asyncio.ProactorEventLoop()
    return asyncio.new_event_loop()
