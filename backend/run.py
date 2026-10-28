"""
BQBQ 后端启动脚本
"""
import os
import sys

import uvicorn

# Windows 启用 ANSI 颜色支持
if sys.platform == "win32":
    os.system("")  # 启用虚拟终端处理

# =============================================================================
#  Windows 上必须指定事件循环，否则并发一高就闪退
# =============================================================================
#
# 症状：后端跑一段时间崩掉，日志里有
#
#     ValueError: too many file descriptors in select()
#
# 原因：uvicorn 内置的 asyncio 循环工厂在 `reload=True`（走子进程）时
# 返回 SelectorEventLoop，底层是 Windows 的 select()，受 FD_SETSIZE
# 限制最多 512 个句柄。本项目同时托管 45 万张图 + CDN 同步 + 机器人上传，
# 很容易破 512。
#
# 完整分析见 app/loop_factory.py 的模块注释。
#
# 用字符串 "模块:属性" 而不是直接传函数：字符串与模块上下文无关，
# reload 子进程按名字重新导入即可，比 pickle 一个可调用对象稳。
LOOP_FACTORY = "app.loop_factory:proactor_loop_factory"


if __name__ == "__main__":
    print("\033[92m=== BQBQ 后端服务器 ===\033[0m")

    if sys.platform == "win32":
        print("    事件循环: ProactorEventLoop (IOCP，无句柄上限)")
    else:
        print("    事件循环: 自定义工厂（非 Windows 下等价于默认）")

    uvicorn.run(
        "app.main:app",
        host="0.0.0.0",
        port=8000,
        reload=True,
        access_log=True,
        loop=LOOP_FACTORY,
        # 加大 TCP accept 队列。
        #
        # 【为什么】uvicorn 默认 backlog=2048，但 Windows 的 IOCP 在
        # 瞬间涌入大量连接时，仍可能在 accept() 注册阶段报
        # `OSError: [WinError 87] 参数错误`（实测 700 并发瞬时连接）。
        # 真实使用远达不到这个量级，调大只是留余量。
        backlog=4096,
    )
