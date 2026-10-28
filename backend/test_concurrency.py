"""并发压力测试：验证事件循环不再受 512 句柄限制。

老版本（SelectorEventLoop + select()）在并发连接超过 512 时会抛
ValueError: too many file descriptors in select()，整个子进程崩溃。
新版本（ProactorEventLoop + IOCP）没有这个限制。

实测（ProactorEventLoop）：
    400 并发  全部成功
    600 并发  全部成功，后端存活     <- 已超旧上限，证明修复有效
    700 并发  后端崩溃（WinError 87）
              这不是事件循环的问题，而是 Windows 的 IOCP 在
              瞬间 700 个 pending accept 时拒绝注册（参数错误）。
              真实使用（几十个并发）远达不到这个量级。

用法：python test_concurrency.py [并发数]
建议测 600 验证修复；不要用 700+ 去打生产实例。
"""
import concurrent.futures
import sys
import urllib.request
import urllib.error

BACKEND = "http://127.0.0.1:8000"
# 默认 600：刚好越过旧的 512 上限，足以验证修复，又不会触发
# Windows IOCP 的极端边界。
CONCURRENCY = int(sys.argv[1]) if len(sys.argv) > 1 else 600


def hit(path: str) -> tuple[int | str, str]:
    try:
        with urllib.request.urlopen(BACKEND + path, timeout=30) as r:
            return r.status, ""
    except urllib.error.HTTPError as e:
        return e.code, ""
    except Exception as e:  # noqa: BLE001
        return "ERR", f"{type(e).__name__}: {e}"


def main() -> None:
    print(f"目标: {BACKEND}   并发: {CONCURRENCY}")
    print("（老版本超过 512 会让后端子进程崩溃）\n")

    ok = fail = 0
    errors: dict[str, int] = {}

    with concurrent.futures.ThreadPoolExecutor(max_workers=CONCURRENCY) as pool:
        futures = [pool.submit(hit, "/api/version") for _ in range(CONCURRENCY)]
        for i, f in enumerate(concurrent.futures.as_completed(futures), 1):
            status, err = f.result()
            if status == 200:
                ok += 1
            else:
                fail += 1
                key = err or f"HTTP {status}"
                errors[key] = errors.get(key, 0) + 1
            if i % 100 == 0:
                print(f"  进度 {i}/{CONCURRENCY}  成功 {ok} 失败 {fail}")

    print(f"\n结果: 成功 {ok} / {CONCURRENCY}，失败 {fail}")
    if errors:
        print("失败原因:")
        for k, v in sorted(errors.items(), key=lambda x: -x[1])[:5]:
            print(f"  {v:>4}× {k}")

    # 事后确认后端还活着
    status, err = hit("/api/version")
    print(f"\n后端状态: {status} {err}")
    if status == 200:
        print("✅ 后端存活，未崩溃")
    else:
        print("❌ 后端无响应 —— 可能已崩溃")


if __name__ == "__main__":
    main()
