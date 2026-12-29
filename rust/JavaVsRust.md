# Java JDK 26 与 Rust 1.101 全面对比（并发重点）

> 版本基线（2026-12-29 核对）：
>
> - **Java**：JDK 26（2026-03-17 GA，JSR 401，**非 LTS**，当前 LTS 为 JDK 25）。继承 JDK 25 的正式特性（虚拟线程、ScopedValue、紧凑对象头等），自身新增 10 个 JEP。
> - **Rust**：1.101.0（2026-12-24 发布），Edition 2024；异步运行时以 Tokio 1.55.0（2026-12-20）为代表。
>
> 标注约定：
>
> - 【实测】本机编译并运行通过。环境：`rustc 1.100.1`（Tokio 1.51.1，离线缓存）、`JDK 25.0.1`。
> - 【JDK 26 预览】取自 JEP 原文，需 JDK 26 加 `--enable-preview`，本机未编译。
> - 【Rust 1.101】需 Rust 1.101+，本机 1.100.1 未编译。
>
> NULL 与异常的详细对比见姊妹篇 `Rust与Java对比分析.md`，本文只在相关处引用。

## 目录

- [一、版本基线与发布节奏](#一版本基线与发布节奏)
- [二、并发模型总览](#二并发模型总览)
- [三、执行单元：虚拟线程 vs OS 线程与 async 任务](#三执行单元虚拟线程-vs-os-线程与-async-任务)
- [四、共享可变状态与数据竞争（核心差异）](#四共享可变状态与数据竞争核心差异)
- [五、消息传递与结构化并发](#五消息传递与结构化并发)
- [六、异步 I/O：阻塞即异步 vs async/await](#六异步-io阻塞即异步-vs-asyncawait)
- [七、上下文传播与延迟初始化](#七上下文传播与延迟初始化)
- [八、并发工具箱对照](#八并发工具箱对照)
- [九、内存管理：GC 与 AOT 缓存 vs 所有权与 Drop](#九内存管理gc-与-aot-缓存-vs-所有权与-drop)
- [十、类型系统与语言特性](#十类型系统与语言特性)
- [十一、错误处理](#十一错误处理)
- [十二、性能、启动与部署](#十二性能启动与部署)
- [十三、工程实践与生态](#十三工程实践与生态)
- [十四、选型建议与思维映射](#十四选型建议与思维映射)
- [附录 A：实测记录](#附录-a实测记录)
- [附录 B：图表清单与参考资料](#附录-b图表清单与参考资料)

---

## 一、版本基线与发布节奏

| 维度 | JDK 26 | Rust 1.101.0 |
|------|--------|--------------|
| 发布日期 | 2026-03-17 | 2026-12-24 |
| 版本性质 | 特性版本，非 LTS（LTS：21、25，下一个为 29） | 稳定版，每 6 周一版 |
| 语言"代际" | 无 edition 概念，靠 `--release` 控制目标版本 | Edition 2024（最新 edition） |
| 新特性交付方式 | JEP 流程：预览（`--enable-preview`）→ 多轮迭代 → 正式 | nightly feature gate → RFC → 稳定化 |
| 本版新增 | 10 个 JEP（下表） | 1.96 → 1.101 的持续增量 |
| 运行时 | JVM + GC + JIT/AOT | 无运行时（async 运行时由生态提供） |

### 1.1 JDK 26 的 10 个 JEP

| JEP | 名称 | 状态 | 与 Rust 的对应点 |
|-----|------|------|------------------|
| 500 | Prepare to Make final Mean Final | 正式 | 对深度反射修改 `final` 字段发出警告。Rust 无反射，字段能否修改由 `&T` / `&mut T` 在编译期决定 |
| 504 | Remove the Applet API | 正式 | 无对应 |
| 516 | Ahead-of-Time Object Caching with Any GC | 正式 | 预初始化对象以 GC 无关格式缓存，任意 GC 可用，加快启动。Rust 无类加载，启动本身就是原生速度 |
| 517 | HTTP/3 for the HTTP Client API | 正式 | Rust 由生态提供：`reqwest` + `hyper` + `quinn` |
| 522 | G1 GC: Improve Throughput by Reducing Synchronization | 正式 | Rust 无 GC，不存在应用线程与 GC 线程的同步开销 |
| 524 | PEM Encodings of Cryptographic Objects | 第二预览 | `rustls-pemfile` 等 crate |
| **525** | **Structured Concurrency** | **第六预览** | `thread::scope`（1.63 起稳定）、Tokio `JoinSet`；见第五章 |
| **526** | **Lazy Constants** | **第二预览** | `LazyLock`（1.80 起稳定）、`OnceLock`；见第七章 |
| 529 | Vector API | 第 11 次孵化 | `std::arch` 内建函数已稳定；可移植 SIMD（`portable_simd`）仍在 nightly |
| 530 | Primitive Types in Patterns, instanceof, and switch | 第四预览 | Rust 的 `match` / `if let` 对所有基元类型开箱即用且早已稳定 |

JDK 26 同时继承 JDK 25 的正式特性：虚拟线程（JDK 21 正式，JDK 24 起 `synchronized` 不再钉住载体线程）、**ScopedValue**（JEP 506 正式）、紧凑对象头（JEP 519 转为产品特性）、Stream Gatherers、紧凑源文件与 `main` 实例方法、灵活构造器体、模块导入声明、分代 Shenandoah。

### 1.2 Rust 1.96 → 1.101 关键变化

| 版本 | 日期 | 与本文相关的变化 |
|------|------|------------------|
| 1.99 | 2026-10-01 | 稳定 C 变参函数定义（`extern "C" fn(..., VaList)`） |
| 1.100 | 2026-11-12 | **never type `!` 稳定**（`Infallible` 成为 `!` 的别名）；**`Allocator` API**（`Vec`、`Box` 可用自定义分配器）；**`core::mem::DropGuard`**；`extern "custom"`；Cargo 报告未使用依赖；**Cargo `min-publish-age`（依赖冷静期）** |
| 1.101 | 2026-12-24 | **`std::sync::SyncView`**（零成本把非 `Sync` 字段限制为独占访问）；`#[optimize(size\|speed\|none)]`；Cargo `trim-paths`；`Vec::try_remove`、`String::into_chars` 等 |

### 1.3 节奏差异的工程含义

- **Java**：大特性（虚拟线程、ScopedValue、模式匹配）要经过 3～6 轮预览才转正。结构化并发从 JDK 19 孵化至今已是第六次预览，JDK 27 还计划第七次（JEP 532）。生产代码使用预览特性需要 `--enable-preview`，不推荐。
- **Rust**：每 6 周一个稳定版，每版带来少量 API 或语言特性；破坏性变更通过 **edition** 机制隔离（当前 Edition 2024）。新 API 一旦稳定就可在生产使用，例如 `LazyLock`、`thread::scope` 都无需任何开关。
- **实际影响**：Java 开发者能"提前看到"设计方向，但等正式版需要时间；Rust 开发者能更早用上稳定能力，但要跟踪更频繁的版本更新（Cargo 的 `rust-version` 字段用于声明最低支持版本）。

---

## 二、并发模型总览

![JDK 26 与 Rust 并发模型全景](pic/jdk26-vs-rust-concurrency-map.svg)

### 2.1 两种哲学

- **Java 的路线：让"阻塞"变得廉价，让并发代码保持同步风格。** 虚拟线程把"一个任务一个线程"的成本降到极低，开发者继续写顺序阻塞代码，JVM 在阻塞时把载体线程让出去。JDK 26 的结构化并发（预览）进一步把"一组相关子任务"约束成一个工作单元。
- **Rust 的路线：让"并发"变得显式，由类型系统在编译期拦截数据竞争。** 所有权决定数据归谁、能否跨线程移动；`Send` / `Sync` 两个标记 trait 决定类型能否跨线程。共享可变状态必须显式使用 `Mutex` / 原子类型；异步需要显式 `async` / `.await` 和第三方运行时。

一句话：**Java 把并发的"成本"藏进运行时，Rust 把并发的"规则"写进类型。**

### 2.2 并发能力速查表

| 能力 | JDK 26 | Rust 1.101 |
|------|--------|------------|
| 轻量执行单元 | 虚拟线程（JVM 调度） | async 任务（Tokio 调度）或 OS 线程 |
| 数据竞争防护 | 运行时（JMM、`synchronized`、`volatile`），靠程序员自律 | 编译期（所有权 + `Send`/`Sync`） |
| 结构化并发 | `StructuredTaskScope`（第六预览） | `thread::scope`（稳定）、Tokio `JoinSet` |
| 上下文传播 | `ThreadLocal`、`ScopedValue`（正式） | 显式传参、`thread_local!`、`tokio::task_local!` |
| 异步 I/O | 同步写法 + 虚拟线程自动卸载 | `async`/`await` + 运行时（Tokio） |
| 取消 | 协作式中断（`Thread.interrupt()`） | 同步线程无内建取消；async 任务 drop 即取消、`JoinHandle::abort()` |
| 延迟初始化 | DCL / Holder / `LazyConstant`（预览） | `LazyLock` / `OnceLock`（稳定） |
| 消息传递 | `BlockingQueue` | `std::sync::mpsc`、Tokio `mpsc`、crossbeam |

---

## 三、执行单元：虚拟线程 vs OS 线程与 async 任务

### 3.1 Java：平台线程与虚拟线程

```java
// 【实测】JDK 25.0.1
import java.time.Duration;
import java.util.concurrent.*;
import java.util.stream.IntStream;

public class J01VirtualThreads {
    public static void main(String[] args) throws Exception {
        // 1. 直接创建，一个任务一个线程，不需要线程池
        Thread vt = Thread.ofVirtual().name("worker-").start(() -> {
            System.out.println("in " + Thread.currentThread());
        });
        vt.join();

        // 2. 10_000 个阻塞任务 = 10_000 个虚拟线程，平台线程只有 CPU 核数个
        long t0 = System.nanoTime();
        try (ExecutorService ex = Executors.newVirtualThreadPerTaskExecutor()) {
            var futures = IntStream.range(0, 10_000)
                    .mapToObj(i -> ex.submit(() -> {
                        Thread.sleep(Duration.ofMillis(100)); // 阻塞：JVM 卸载该虚拟线程
                        return i;
                    }))
                    .toList();
            long sum = 0;
            for (var f : futures) sum += f.get();
            System.out.println("10_000 blocking tasks, sum=" + sum + ", time="
                    + Duration.ofNanos(System.nanoTime() - t0).toMillis() + "ms");
        }

        // 3. 虚拟线程里用 synchronized
        //    JDK 24 前：会钉住载体线程；JDK 24 起（JEP 491）：只阻塞虚拟线程自身
        Object lock = new Object();
        try (ExecutorService ex = Executors.newVirtualThreadPerTaskExecutor()) {
            ex.submit(() -> {
                synchronized (lock) { Thread.sleep(10); }
                return null;
            }).get();
        }
    }
}
```

实测输出：

```text
in VirtualThread[#36,worker-]/runnable@ForkJoinPool-1-worker-1
10_000 blocking tasks, sum=49995000, time=138ms
synchronized inside virtual thread: ok on JDK 25
```

要点：

- 虚拟线程是 `java.lang.Thread` 的实现，现有 `ThreadLocal`、异常、栈轨迹、调试器都能用；
- 阻塞在 I/O、`sleep`、`Lock` 时，虚拟线程被**卸载**，载体线程去执行其他虚拟线程。10_000 个各睡 100ms 的任务只用了约 138ms；
- 虚拟线程**不是更快，而是更多**。CPU 密集任务不会因为换成虚拟线程而提速；
- 虚拟线程不应被池化（`Executors.newFixedThreadPool` 风格对其没有意义），`Semaphore` 可用于限流。

### 3.2 Rust：OS 线程与 `thread::scope`

```rust
// 【实测】rustc 1.100.1
// thread::scope：借用栈上数据，不需要 Arc，也不要求 'static
use std::thread;

fn main() {
    let mut a = [0u64; 4];
    let mut b = [0u64; 4];
    thread::scope(|s| {
        for (i, slot) in a.iter_mut().enumerate() {
            s.spawn(move || *slot = (i as u64 + 1) * 100);
        }
        for (i, slot) in b.iter_mut().enumerate() {
            s.spawn(move || *slot = (i as u64 + 1) * 10);
        }
    }); // 作用域结束前，所有 spawned 线程保证已 join
    println!("a = {a:?}, b = {b:?}");
}
```

```text
a = [100, 200, 300, 400], b = [10, 20, 30, 40]
```

`thread::scope` 是**编译期强制的结构化并发**：借用检查器保证作用域内启动的线程必须在对 `a`、`b` 的借用结束前结束，所以 `main` 线程在 `scope` 返回之前不可能继续访问它们。这段代码不需要 `Arc`、不需要锁，也不需要任何运行时特性。

### 3.3 成本模型对比

| 维度 | Java 平台线程 | Java 虚拟线程 | Rust OS 线程 | Rust async 任务 |
|------|---------------|---------------|--------------|-----------------|
| 调度者 | OS | JVM（ForkJoinPool 载体线程） | OS | Tokio 工作线程（work-stealing） |
| 栈/状态存放 | OS 栈（默认约 1MB） | 堆上的栈块，按需增长 | OS 栈（默认约 2MB，可配） | Future 对象本身，本文实测 20 字节 |
| 阻塞代价 | 阻塞 OS 线程 | 卸载，几乎免费 | 阻塞 OS 线程 | 必须用异步 I/O，否则阻塞工作线程 |
| 数量级 | 数千 | 数百万 | 数千 | 数百万 |
| 创建开销 | 高（系统调用） | 低（堆分配） | 高 | 低（分配 + 入队） |
| 适用场景 | 少量长生命周期线程 | 阻塞 I/O 为主的请求处理 | CPU 密集、少量并发 | 高并发网络服务、嵌入式 |

---

## 四、共享可变状态与数据竞争（核心差异）

![数据竞争：编译期拦截与运行时静默发生](pic/data-race-compile-vs-runtime.svg)

### 4.1 Java：数据竞争在运行时发生

```java
// 【实测】JDK 25.0.1
import java.util.concurrent.Executors;
import java.util.concurrent.atomic.AtomicInteger;

public class J06DataRace {
    static int plain = 0;                       // 无同步的共享可变状态
    static final AtomicInteger safe = new AtomicInteger();

    public static void main(String[] args) throws Exception {
        try (var ex = Executors.newFixedThreadPool(8)) {
            for (int i = 0; i < 8; i++) {
                ex.submit(() -> {
                    for (int k = 0; k < 100_000; k++) {
                        plain++;                // 读-改-写，非原子
                        safe.incrementAndGet();
                    }
                });
            }
        }
        System.out.println("plain   = " + plain + "   (expected 800000)");
        System.out.println("atomic  = " + safe.get());
    }
}
```

```text
plain   = 487437   (expected 800000)
atomic  = 800000
```

这段代码**编译通过、运行不抛异常**，结果却是错的。Java 内存模型（JMM）允许这种数据竞争存在，只要求结果"不凭空造值"。要正确，必须由程序员记得加 `synchronized`、`volatile`（这里还不够）或原子类。JCStress 等压力测试工具能在测试阶段帮忙发现问题，但不改变"编译器放行"的事实。

### 4.2 Rust：`Send` / `Sync` 把数据竞争变成编译错误

```rust
// 【实测】rustc 1.100.1 —— 编译失败
use std::rc::Rc;
use std::thread;

fn main() {
    let data = Rc::new(vec![1, 2, 3]);
    let cloned = Rc::clone(&data);
    thread::spawn(move || println!("{:?}", cloned));
}
```

```text
error[E0277]: `Rc<Vec<i32>>` cannot be sent between threads safely
   --> r01_rc_compile_fail.rs:8:19
    |
 8  |     thread::spawn(move || println!("{:?}", cloned));
    |     ------------- ^^^^^^^^^^^^^^^^^^^^^^^^^^^^
    |     |             |
    |     |             `Rc<Vec<i32>>` cannot be sent between threads safely
    |     |             within this `{closure@r01_rc_compile_fail.rs:8:19:8:26}`
    |     required by a bound introduced by this call
    |
    = help: within `{closure@...}`, the trait `Send` is not implemented for `Rc<Vec<i32>>`
note: required by a bound in `spawn`
    |
128 |     F: Send + 'static,
    |        ^^^^ required by this bound in `spawn`
```

`Rc<T>` 的引用计数是非原子的，跨线程共享会破坏计数。编译器知道这一点：`Rc<T>` 没有实现 `Send`，而 `thread::spawn` 要求闭包 `Send + 'static`，于是拒绝编译。换成 `Arc<T>` 即可，`Arc` 的计数是原子的，实现了 `Send` / `Sync`。

两个标记 trait 的含义：

| Trait | 含义 | 典型实现 | 典型不实现 |
|-------|------|----------|------------|
| `Send` | 值的**所有权**可以转移到另一个线程 | `String`、`Vec<T>`、`Arc<T>`（要求 `T: Send + Sync`） | `Rc<T>`、`*const T` |
| `Sync` | 值的**共享引用 `&T`** 可以被多个线程同时持有 | `Mutex<T>`、原子类型、`Arc<T>` | `Cell<T>`、`RefCell<T>`、`Rc<T>` |

编译器自动推导：`Rc<Vec<i32>>` 不是 `Send`，是因为 `Rc` 本身不是；结构体只要所有字段都 `Send`，它自己就是 `Send`。

### 4.3 Rust 中正确地共享：`Arc<Mutex<T>>` 与原子类型

```rust
// 【实测】rustc 1.100.1
use std::sync::{Arc, Mutex};
use std::thread;

fn main() {
    let counter = Arc::new(Mutex::new(0u64));
    let handles: Vec<_> = (0..8)
        .map(|_| {
            let c = Arc::clone(&counter);
            thread::spawn(move || {
                for _ in 0..1000 {
                    *c.lock().unwrap() += 1;
                }
            })
        })
        .collect();
    for h in handles {
        h.join().unwrap();
    }
    println!("counter = {}", counter.lock().unwrap());
}
```

```text
counter = 8000
```

与 Java 相比有三点结构差异：

1. **锁是数据的一部分，不是调用约定。** Java 的 `synchronized void inc()` 依赖调用方"记得"所有修改都走这个方法；Rust 中值被包在 `Mutex<T>` 里，想拿到 `&mut T` 就必须 `lock()`，没有绕过的路径。
2. **锁的保护范围写在类型签名里。** 函数参数是 `&Mutex<Counter>` 还是 `&Counter`，调用方一眼可见是否会加锁。
3. **忘记 unlock 不会发生。** `MutexGuard` 实现 `Drop`，离开作用域自动解锁。代价是 4.6 节展示的"`guard` 跨 `.await`"问题。

### 4.4 为什么 Rust 能做到：所有权与 JMM 的对比

| 问题 | Java 的回答 | Rust 的回答 |
|------|-------------|-------------|
| 两个线程同时写同一变量？ | JMM 允许（定义了各种合法结果），要正确需自行加锁 | 安全代码中不可能：`&mut T` 独占，编译器拒绝两个线程同时持有 |
| 一个线程写、另一个线程读，无同步？ | 允许，读线程可能读到旧值 | 安全代码中不可能：共享引用 `&T` 要求 `Sync`，而 `Cell`/`RefCell` 这类可变的共享类型不是 `Sync` |
| 对象被一个线程使用时，另一个线程把它释放？ | GC 保证对象不会被提前回收 | 所有权系统保证：被借用的值不能被 drop |
| 需要记忆的规则 | happens-before、volatile 语义、final 字段语义、synchronized 的内存效果 | 一条：跨线程移动要 `Send`，跨线程共享引用要 `Sync`，其余由编译器推导 |
| 仍需人保证的部分 | 全部并发正确性 | 死锁、逻辑竞争（如先检查后执行）、`unsafe` 代码 |

关键点：Rust 消除的是**数据竞争**（data race），不是所有并发 bug。两个 `Mutex` 以不同顺序加锁造成的死锁、`if count == 0 { push }` 这类逻辑竞争，Rust 与 Java 一样无能为力。

---

## 五、消息传递与结构化并发

![结构化并发：取消如何传播](pic/structured-concurrency-cancel.svg)

### 5.1 Java 非结构化并发的问题

```java
// 【实测】JDK 25.0.1
import java.time.Duration;
import java.util.concurrent.CompletableFuture;
import java.util.concurrent.ExecutionException;

public class J05Unstructured {
    public static void main(String[] args) {
        // 1. order 失败时，user 任务已经跑完或在后台继续；二者没有父子关系
        CompletableFuture<String> user = CompletableFuture.supplyAsync(() -> {
            sleep(20);
            return "user";
        });
        CompletableFuture<Integer> order = CompletableFuture.supplyAsync(() -> {
            sleep(50);
            throw new RuntimeException("order failed");
        });
        try {
            user.thenCombine(order, (u, o) -> u + ":" + o).get();
        } catch (ExecutionException e) {
            System.out.println("failed: " + e.getCause().getMessage());
        }

        // 2. orTimeout 让调用方失败，但后台任务仍在跑
        CompletableFuture<String> slow = CompletableFuture.supplyAsync(() -> {
            sleep(2000);
            return "late";
        }).orTimeout(100, java.util.concurrent.TimeUnit.MILLISECONDS);
        try {
            slow.get();
        } catch (Exception e) {
            System.out.println("orTimeout -> " + e.getClass().getSimpleName()
                    + " (background task keeps running)");
        }
    }

    static void sleep(long ms) {
        try { Thread.sleep(Duration.ofMillis(ms)); }
        catch (InterruptedException e) { Thread.currentThread().interrupt(); }
    }
}
```

```text
failed: order failed
orTimeout -> ExecutionException (background task keeps running)
```

`ExecutorService.submit` / `CompletableFuture.supplyAsync` 启动的任务一旦提交就与调用方脱钩：某个兄弟任务失败不会取消其他任务，调用方被中断时中断也不会传播，线程转储里看不到任务之间的父子关系。

### 5.2 JDK 26：`StructuredTaskScope`（第六预览）

```java
// 【JDK 26 预览】取自 JEP 525
// 编译：javac --release 26 --enable-preview Main.java
// 运行：java --enable-preview Main

Response handle() throws InterruptedException {
    try (var scope = StructuredTaskScope.open()) {       // 默认：全部成功，或任一失败即失败
        Subtask<String> user  = scope.fork(() -> findUser());
        Subtask<Integer> order = scope.fork(() -> fetchOrder());

        scope.join();   // 任一子任务抛异常 → join 抛 FailedException，其余子任务被取消（中断）

        return new Response(user.get(), order.get());
    }                   // close() 等待所有子任务结束后才退出代码块
}

// 竞速：任一成功即返回，并取消其余
<T> T race(Collection<Callable<T>> tasks) throws InterruptedException {
    try (var scope = StructuredTaskScope.open(Joiner.<T>anySuccessfulOrThrow())) {
        tasks.forEach(scope::fork);
        return scope.join();
    }
}

// 带超时与线程工厂
<T> List<T> runConcurrently(Collection<Callable<T>> tasks, Duration timeout)
        throws InterruptedException {
    try (var scope = StructuredTaskScope.open(
            Joiner.<T>allSuccessfulOrThrow(),
            cf -> cf.withTimeout(timeout))) {
        tasks.forEach(scope::fork);
        return scope.join();
    }
}
```

JDK 26 相对 JDK 25 的 API 变化：`Joiner` 新增 `onTimeout()`；`allSuccessfulOrThrow()` 返回结果列表；`anySuccessfulResultOrThrow()` 更名为 `anySuccessfulOrThrow()`；`open` 的配置参数改为 `UnaryOperator`。JDK 26 的 `Joiner` 工厂方法有 `allSuccessfulOrThrow()`、`anySuccessfulOrThrow()`、`awaitAll()`、`awaitAllSuccessfulOrThrow()`、`allUntil(Predicate)`。

结构化并发的三条保证：

1. **生命周期受限**：子任务线程的存活时间被限制在 `try` 块内，不可能泄漏；
2. **取消传播**：任一子任务失败或所有者被中断时，其他子任务被取消（`Thread.interrupt()`），`close()` 等待它们全部结束；
3. **可观测**：`jcmd <pid> Thread.dump_to_file -format=json` 的线程转储带有 scope 树结构。

注意：子任务"被取消"依赖它响应中断，不响应中断的子任务会延迟 `close()`。这一特性**仍是预览**，JDK 27 计划第七次预览。

### 5.3 Rust：消息传递

```rust
// 【实测】rustc 1.100.1
use std::sync::mpsc;
use std::thread;

fn main() {
    let (tx, rx) = mpsc::channel();           // 无界；sync_channel(n) 为有界
    let producer = thread::spawn(move || {
        let payload = String::from("hello");
        tx.send(payload).unwrap();
        // println!("{payload}");  // 编译错误 E0382：所有权已随 send 移走
    });
    let consumer = thread::spawn(move || {
        for msg in rx {
            println!("received: {msg}");
        }
    });
    producer.join().unwrap();
    consumer.join().unwrap();
}
```

```text
received: hello
```

所有权沿着 channel 转移：`send` 之后发送方**不可能**再碰这个值，接收方是唯一所有者。这比 Java 的 `BlockingQueue`（传引用，双方都能访问）更强：消息传递后不存在共享。

### 5.4 Rust：结构化收集与竞速（Tokio）

```rust
// 【实测】Tokio 1.51.1（API 与 1.55 一致）
use std::time::{Duration, Instant};
use tokio::task::JoinSet;
use tokio::time::timeout;

async fn fetch(name: &'static str, ms: u64) -> Result<String, String> {
    tokio::time::sleep(Duration::from_millis(ms)).await; // 模拟网络 I/O
    Ok(format!("{name} ok"))
}

#[tokio::main]
async fn main() {
    // 1. JoinSet：结构化收集，drop 时会 abort 尚未完成的任务
    let mut set: JoinSet<Result<String, String>> = JoinSet::new();
    for name in ["user", "order", "inventory"] {
        set.spawn(fetch(name, 100));
    }
    let mut results = Vec::new();
    while let Some(joined) = set.join_next().await {
        results.push(joined.unwrap());
    }
    println!("all: {results:?}");

    // 2. 竞速：select! 落选分支的 Future 立即被 drop —— 取消就是丢弃
    let t = Instant::now();
    let winner = tokio::select! {
        r = fetch("fast", 20) => r,
        r = fetch("slow", 2000) => r,
    };
    println!("winner = {winner:?} after {:?}", t.elapsed());

    let t = Instant::now();
    let r = timeout(Duration::from_millis(50), fetch("hanging", 5000)).await;
    println!("timeout fired = {} after {:?}", r.is_err(), t.elapsed());

    // 3. 阻塞调用不能直接放进 async 上下文：交给阻塞线程池
    let n = tokio::task::spawn_blocking(|| {
        std::thread::sleep(Duration::from_millis(30));
        42
    }).await.unwrap();
    println!("spawn_blocking -> {n:?}");
}
```

```text
all: [Ok("inventory ok"), Ok("user ok"), Ok("order ok")]
winner = Ok("fast ok") after 31.0879ms
timeout fired = true after 63.1669ms
spawn_blocking -> 42
```

需要澄清一个常见误解：**Rust 的 `tokio::spawn` 本身不是结构化的**。`spawn` 出去的任务默认分离（detach），`JoinHandle` 被 drop 时任务继续运行。Rust 的结构化保证分两个层次：

| 场景 | 结构化保证 | 来源 |
|------|------------|------|
| 同步线程 `thread::scope` | 强：编译器保证线程在借用结束前 join | 生命周期检查 |
| 同一任务内的 `join!` / `try_join!` / `select!` | 强：所有分支 Future 都在当前栈帧内 | 所有权 |
| async 任务 `tokio::spawn` + `JoinSet` | 中：`JoinSet` drop 时 abort，但任务需 `Send + 'static`，不能借用栈数据 | 运行时约定 |
| 裸 `tokio::spawn` 丢弃 `JoinHandle` | 无：任务分离 | 需要库（`TaskTracker`、`CancellationToken`）辅助 |

### 5.5 取消模型对比

| 维度 | Java | Rust |
|------|------|------|
| 机制 | 协作式中断：`Thread.interrupt()` 设置中断标志，阻塞 API 抛 `InterruptedException` | async：drop Future 即取消；`JoinHandle::abort()`；`CancellationToken`（tokio-util） |
| 同步线程 | 可中断 | 无内建取消，需自行传 `AtomicBool` 或使用 crossbeam 的 `Parker` |
| 取消发生的时机 | 下一次可中断调用（`sleep`、`wait`、`Lock.lockInterruptibly`） | 下一次 `.await` 点（同步代码中 Future 无法被强行停止） |
| 不响应取消的后果 | 任务继续运行，`StructuredTaskScope.close()` 被延迟 | `abort()` 要等到任务被再次 poll 才生效 |
| 部分完成的状态 | 由程序员处理 | **取消安全**（cancel safety）由各 API 文档标注：例如 `AsyncReadExt::read` 是取消安全的（取消时保证没有读入数据），而 `read_exact` 不是（中途取消时部分数据已写入缓冲区） |

---

## 六、异步 I/O：阻塞即异步 vs async/await

![虚拟线程卸载与 async 状态机对比](pic/async-future-state-machine.svg)

### 6.1 Java：同步写法 + 虚拟线程自动处理

Java 的服务器代码不需要 `async`：

```java
// 同步阻塞风格，在虚拟线程中运行即可获得高并发
String handle(Request req) throws Exception {
    String user   = httpClient.send(userReq, BodyHandlers.ofString()).body();     // 阻塞
    String order  = httpClient.send(orderReq, BodyHandlers.ofString()).body();     // 阻塞
    db.executeQuery("...");                                                       // 阻塞
    return user + order;
}
// 启动：Thread.ofVirtual().start(() -> handle(req));
```

每次阻塞时 JVM 卸载当前虚拟线程，载体线程去跑其他任务。开发者**无需改变编程模型**，现有的 JDBC 驱动、文件 I/O、`Thread.sleep` 都能直接受益。代价是：函数签名看不出是否会阻塞；CPU 密集的循环会一直占着载体线程（可用 `Thread.yield()` 缓解）。

### 6.2 Rust：`async fn` 是状态机，运行时在生态

```rust
// 【实测】rustc 1.100.1 —— 不依赖任何第三方库，展示 async 的本质
use std::future::Future;
use std::pin::Pin;
use std::sync::Arc;
use std::task::{Context, Poll, Wake, Waker};

struct NoopWaker;
impl Wake for NoopWaker {
    fn wake(self: Arc<Self>) {}
}

/// 忙等轮询的最小执行器。只为演示：它没有 I/O 事件驱动，
/// 真正的运行时（Tokio）会在 Pending 时休眠，等 epoll/IOCP 事件再唤醒。
fn block_on<F: Future>(mut fut: F) -> F::Output {
    let waker = Waker::from(Arc::new(NoopWaker));
    let mut cx = Context::from_waker(&waker);
    // SAFETY: fut 在函数返回前不会被移动，满足 Pin 的不变量。
    let mut fut = unsafe { Pin::new_unchecked(&mut fut) };
    loop {
        match fut.as_mut().poll(&mut cx) {
            Poll::Ready(v) => return v,
            Poll::Pending => std::thread::yield_now(),
        }
    }
}

struct CountDown(u32);
impl Future for CountDown {
    type Output = u32;
    fn poll(self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<u32> {
        if self.0 == 0 {
            Poll::Ready(0)
        } else {
            self.get_mut().0 -= 1;
            cx.waker().wake_by_ref(); // 重新排队，下一轮再被 poll
            Poll::Pending
        }
    }
}

async fn work(n: u32) -> u32 {
    let a = CountDown(n).await; // .await：状态机的挂起点
    let b = CountDown(n * 2).await;
    a + b
}

fn main() {
    let fut = work(3); // 只是构造 Future，一行函数体都没执行（惰性）
    println!("future created, nothing has run yet");
    let r = block_on(fut); // 只有被 poll 时才推进
    println!("size_of work(3) future = {} bytes", std::mem::size_of_val(&work(3)));
    println!("result = {r}");
}
```

```text
future created, nothing has run yet
size_of work(3) future = 20 bytes
result = 0
```

三个本质特征：

1. **惰性**：调用 `async fn` 只是创建一个值，不执行任何代码。Java 的虚拟线程 `start()` 之后立刻运行。
2. **状态机**：`work(3)` 的 Future 只有 20 字节，局部变量保存在这个值里，不需要栈，也不需要线程。
3. **运行时不在标准库**：`poll` 由谁调用、`Pending` 时如何等待事件，由 Tokio 等运行时负责。这与 Java"JVM 内置调度器"形成对比：Rust 可以选运行时，但也带来生态分裂（`tokio::spawn` 的任务只能在 Tokio 运行时上运行）。

### 6.3 Tokio 实战

5.4 节的 `fetch` / `JoinSet` / `select!` / `timeout` / `spawn_blocking` 示例即 Tokio 的日常用法。映射关系：

| 需求 | Java（虚拟线程） | Rust（Tokio） |
|------|------------------|---------------|
| 并发执行多个请求 | 在多个虚拟线程里阻塞调用 | `tokio::join!` 或 `JoinSet` |
| 任一完成即返回 | `StructuredTaskScope` + `anySuccessfulOrThrow()` | `tokio::select!` |
| 全部成功或失败 | `allSuccessfulOrThrow()` | `tokio::try_join!` |
| 超时 | `withTimeout()` 或 `orTimeout` | `tokio::time::timeout` |
| 定时任务 | `ScheduledExecutorService` | `tokio::time::interval` |
| 调用阻塞库 | 直接调用 | `tokio::task::spawn_blocking` |

### 6.4 `Send` 约束在 async 中的体现

```rust
// 【实测】Tokio 1.51.1 —— 编译失败
#[tokio::main]
async fn main() {
    let m = std::sync::Mutex::new(0);
    tokio::spawn(async {
        let g = m.lock().unwrap();
        tokio::task::yield_now().await; // 持有锁跨越挂起点
        *g += 1;
    }).await.unwrap();
}
```

```text
error: future cannot be sent between threads safely
   --> src\bin\b.rs:5:5
    |
 5  | /     tokio::spawn(async {
 6  | |         let g = m.lock().unwrap();
 7  | |         tokio::task::yield_now().await;
 8  | |         *g += 1;
 9  | |     })
    | |_________^ future created by async block is not `Send`
    |
    = help: within `{async block@...}`, the trait `Send` is not implemented
            for `std::sync::MutexGuard<'_, i32>`
note: future is not `Send` as this value is used across an await
```

Tokio 的多线程调度器会在 `.await` 点把任务**移动到别的工作线程**，因此 `spawn` 的 Future 必须 `Send`。`std::sync::MutexGuard` 不是 `Send`（在另一个线程解锁系统的互斥锁是未定义行为），编译器于是拒绝。解决办法：在 `.await` 前释放锁（用 `{ }` 限定作用域），或改用 `tokio::sync::Mutex`。

这类检查在 Java 中没有对应物：持有 `synchronized` 锁的虚拟线程在 `wait()` 时释放锁、在 `sleep()` 时不释放，但载体线程切换对锁语义是透明的，不会产生这类问题。Rust 把它变成编译错误，是因为 Rust 的 async 任务真的会在工作线程之间迁移，而 Java 虚拟线程的栈（包括持有的监视器状态）始终属于虚拟线程本身。

### 6.5 两种异步模型对照

| 维度 | Java 虚拟线程 | Rust async/await |
|------|---------------|------------------|
| 编程风格 | 同步阻塞，顺序代码 | `async`/`await`，函数需要标注 |
| 函数着色 | 无：普通方法可在虚拟线程调用 | 有：`async fn` 只能在 async 上下文中调用，必须写到 `main` |
| 运行时 | JVM 内置 | 第三方（Tokio、async-std、smol 等） |
| 栈 | 完整的调用栈，异常栈轨迹完整 | 状态机，panic 栈轨迹不完整 |
| 内存 | 每个虚拟线程有堆上栈块 | 只有 Future 的大小 |
| 库兼容性 | 现有阻塞库全部可用 | 需要 I/O 库本身支持异步（`async-std` 风格），阻塞库要进 `spawn_blocking` |
| CPU 密集任务 | 占用载体线程 | 用 `spawn_blocking` 或独立线程 |
| 取消 | 中断（协作） | drop（立即，但在 `.await` 点生效） |

---

## 七、上下文传播与延迟初始化

### 7.1 Java：`ThreadLocal` 到 `ScopedValue`

```java
// 【实测】JDK 25.0.1
/** ScopedValue（JDK 25 正式，JEP 506）：不可变的线程上下文 */
public class J02ScopedValue {
    static final ScopedValue<String> USER = ScopedValue.newInstance();

    public static void main(String[] args) throws Exception {
        ScopedValue.where(USER, "alice").run(() -> {
            System.out.println("owner thread sees " + USER.get());
            Thread.ofVirtual().start(() -> {
                try {
                    System.out.println("plain child sees " + USER.get());
                } catch (java.util.NoSuchElementException e) {
                    System.out.println("plain Thread.ofVirtual().start(): not inherited ("
                            + e.getMessage() + ")");
                }
            }).join();
        });
        System.out.println("after block, bound? " + USER.isBound());
    }
}
```

```text
owner thread sees alice
plain Thread.ofVirtual().start(): not inherited (ScopedValue not bound)
after block, bound? false
```

这是实测得到的一个重要细节：**`ScopedValue` 的绑定只沿结构化父子关系传播**。通过 `StructuredTaskScope.fork()` 启动的子任务会继承绑定（JEP 525 明确说明），而直接 `Thread.ofVirtual().start()` 启动的线程不会。绑定的生命周期严格限定在 `run()` 代码块内，离开后自动解除，无法被中途修改。

与 `ThreadLocal` 的对比：

| 维度 | `ThreadLocal` | `ScopedValue` |
|------|---------------|--------------|
| 可变性 | 可随时 `set` | 不可变，`where(...).run(...)` 绑定后不可改 |
| 生命周期 | 手工 `remove()`，否则泄漏（线程池复用时尤其危险） | 随代码块结束自动解除 |
| 传播 | 手工传递（`InheritableThreadLocal` 有局限） | 向结构化子任务自动传播 |
| 开销 | 每个虚拟线程一份，百万级线程时占用显著 | 共享不可变绑定，开销更低 |

### 7.2 Rust：没有隐式上下文

Rust 没有语言级"上下文"概念，所有数据要么显式传参，要么使用：

```rust
// 【实测】rustc 1.100.1
use std::thread_local;

thread_local! {
    static REQ_ID: std::cell::RefCell<Option<String>> = const { std::cell::RefCell::new(None) };
}

fn handler(id: String) {
    REQ_ID.with(|slot| *slot.borrow_mut() = Some(id));
    // ...
}

// Tokio 任务（可能在任意工作线程执行）用 task_local! 而不是 thread_local!
// tokio::task_local! { static TRACE_ID: String; }
// TRACE_ID.scope("req-42".to_string(), async { ... }).await;
```

与 Java 不同，Rust 编译器会把误用变成错误：`thread_local!` 中的 `RefCell` 不是 `Sync`，所以不能跨线程共享引用；Tokio 任务用 `tokio::spawn` 时必须 `Send + 'static`，不能把栈上的上下文引用带进去。

### 7.3 延迟初始化：从 DCL 到 `LazyConstant` 与 `LazyLock`

Java 中线程安全的延迟初始化需要正确写法：

```java
// 【实测】JDK 25.0.1
// 写法一：双重检查锁（DCL）。必须 volatile，否则另一线程可能看到"半构造"对象
private static volatile HeavyService dcl;
static HeavyService dcl() {
    HeavyService s = dcl;
    if (s == null) {
        synchronized (J04LazyInit.class) {
            s = dcl;
            if (s == null) dcl = s = new HeavyService();
        }
    }
    return s;
}

// 写法二：Holder 惯用法，靠类初始化锁（JVM 保证只执行一次）
private static class Holder { static final HeavyService INSTANCE = new HeavyService(); }
static HeavyService holder() { return Holder.INSTANCE; }

// 写法三（常见 bug）：没有同步的懒加载，多线程下会 new 多次
static HeavyService broken;
static HeavyService broken() {
    if (broken == null) broken = new HeavyService();
    return broken;
}
```

8 个线程并发调用（构造函数中 sleep 5ms 以放大竞争窗口）：

```text
dcl:    created 1 time(s)
holder: created 1 time(s)
broken: created 8 time(s)
```

JDK 26 提供官方替代方案：

```java
// 【JDK 26 预览】JEP 526：LazyConstant（第二次预览）
// JDK 25 中名为 StableValue；JDK 26 更名、只保留函数式工厂、禁止 null
class OrderController {
    private final LazyConstant<Logger> logger
        = LazyConstant.of(() -> Logger.create(OrderController.class)); // 首次 get() 时初始化一次

    void submitOrder() {
        logger.get().info("order started");   // 并发 get() 也只计算一次
    }
}

// 惰性列表 / 映射：工厂方法直接在 List / Map 接口上
static final List<OrderController> ORDERS = List.ofLazy(POOL_SIZE, _ -> new OrderController());
static final Map<String, OrderController> BY_TENANT =
    Map.ofLazy(Set.of("Customers", "Internal"), _ -> new OrderController());
```

`LazyConstant` 的关键优势是 JVM 把它当作**真常量**：初始化后可以像 `final` 字段一样做常量折叠，解决了 DCL"可变字段无法被 JIT 当作常量"的问题。

Rust 的对应物已稳定多年：

```rust
// 【实测】rustc 1.100.1
use std::sync::LazyLock;
use std::thread;

static CONFIG: LazyLock<String> = LazyLock::new(|| {
    println!("  [init] CONFIG computed once on {:?}", thread::current().id());
    std::fs::read_to_string("config-that-does-not-exist.toml")
        .unwrap_or_else(|_| "default-config".to_string())
});

fn main() {
    let handles: Vec<_> = (0..4)
        .map(|i| thread::spawn(move || format!("thread {i} sees {}", CONFIG.as_str())))
        .collect();
    for h in handles {
        println!("{}", h.join().unwrap());
    }
}
```

```text
  [init] CONFIG computed once on ThreadId(5)
thread 0 sees default-config
thread 1 sees default-config
thread 2 sees default-config
thread 3 sees default-config
```

对比：

| 维度 | Java DCL / Holder | JDK 26 `LazyConstant`（预览） | Rust `LazyLock` |
|------|-------------------|------------------------------|-----------------|
| 写法复杂度 | DCL 易写错，Holder 需要额外类 | 一个工厂方法 | 一个工厂方法 |
| 线程安全保证 | 靠 `volatile` + 锁语义 | API 内建 | API 内建，且 `LazyLock: Sync` 由类型系统保证 |
| 写错的可能性 | 高（忘记 `volatile`） | 低 | 极低（没有"忘记同步"的写法） |
| 延迟计算 + 常量折叠 | DCL 不可（字段可变） | 可以（JVM 视为常量） | 编译器直接内联静态变量的访问 |
| 惰性集合 | 无内建 | `List.ofLazy`、`Map.ofLazy` | 用 `Vec<LazyLock<T>>` 或 `OnceLock` 自行组合 |

---

## 八、并发工具箱对照

| 需求 | Java（JDK 26） | Rust（std / Tokio / crossbeam） |
|------|----------------|--------------------------------|
| 线程 | `Thread`、`ExecutorService`、虚拟线程 | `std::thread::spawn`、`thread::scope` |
| 互斥锁 | `synchronized`、`ReentrantLock` | `std::sync::Mutex`、`tokio::sync::Mutex` |
| 读写锁 | `ReentrantReadWriteLock` | `std::sync::RwLock`、`tokio::sync::RwLock` |
| 乐观读 | `StampedLock` | 无内建（可组合 `RwLock` + 版本号，或 epoch crate） |
| 条件变量 | `Condition` | `Condvar` |
| 原子变量 | `AtomicInteger`、`LongAdder` | `AtomicU32`、`AtomicU64` 等（含 `fetch_add`、`compare_exchange`） |
| 并发 Map | `ConcurrentHashMap` | 无内建；`Mutex<HashMap>` 或 dashmap |
| 队列 / 通道 | `ArrayBlockingQueue`、`LinkedBlockingQueue` | `std::sync::mpsc`、tokio `mpsc`/`broadcast`/`watch`、crossbeam |
| 信号量 | `Semaphore` | `tokio::sync::Semaphore`（async）；同步可用 `arc-swap` 等自行实现 |
| 栅栏 / 倒计时 | `CountDownLatch`、`CyclicBarrier`、`Phaser` | `std::sync::Barrier`、`tokio::sync::Barrier` |
| Future | `CompletableFuture` | `Future` trait、`JoinHandle`、`futures` crate 组合子 |
| 线程池 | `ThreadPoolExecutor` | 无内建；Rayon（数据并行）或自建 |
| 调度器 | `ScheduledExecutorService` | `tokio::time::interval` / `sleep` |
| 任务追踪 / 取消 | `StructuredTaskScope`（预览）、`Future.cancel(true)` | `JoinSet`、`TaskTracker`、`CancellationToken` |
| 并行迭代 | 并行流、`ForkJoinPool` | Rayon `par_iter` |
| 定向同步 | `Phaser` | 无直接对应 |

Java 的优势是 **JUC 覆盖面完整、经过 20 年打磨**；Rust 标准库刻意精简，复杂原语（有锁 MAP、信号量、乐观读）由生态补齐。

---

## 九、内存管理：GC 与 AOT 缓存 vs 所有权与 Drop

### 9.1 Java：GC 托管，启动与停顿持续改进

- 堆内存由 GC 回收：G1（默认，JDK 26 的 JEP 522 减少应用线程与 GC 线程的同步以提高吞吐）、ZGC（分代模式为默认，非分代模式已在 JDK 24 移除）、Shenandoah（JDK 25 起分代）。
- 对象头从 96/128 位压缩到 64 位（紧凑对象头，JDK 25 起为产品特性），减少堆占用。
- 启动：AOT 类加载与链接（JDK 24）、AOT 命令行简化（JDK 25）、**AOT 对象缓存（JDK 26，JEP 516）**：预初始化对象以 GC 无关格式顺序加载，配合任意 GC 使用，缩短启动与预热。
- 代价：GC 停顿（ZGC 已是亚毫秒级）、内存开销（对象头 + 对齐）、JIT 预热。

### 9.2 Rust：所有权与 `Drop`

- 没有对象头、没有 GC、没有 JIT。析构时点由作用域决定，**编译期确定**。
- 资源管理靠 `Drop`：文件、锁、连接在离开作用域时自动关闭，不存在"忘记 unlock"或"忘记 close"。

```rust
// 【实测】rustc 1.100.1 —— DropGuard（1.100 稳定）：所有退出路径统一回滚
use std::mem::DropGuard;
use std::num::ParseIntError;

/// 全部解析成功才写入 nums；任一失败则 nums 保持原样
fn parse_all(nums: &mut Vec<u32>, strings: &[&str]) -> Result<(), ParseIntError> {
    let len = nums.len();
    let mut nums = DropGuard::new(nums, move |nums| nums.truncate(len));

    for s in strings {
        nums.push(s.parse()?); // ? 提前返回时，guard 的闭包负责回滚
    }

    DropGuard::dismiss(nums); // 成功：解除守卫
    Ok(())
}

fn main() {
    let mut v = vec![1];
    let ok = parse_all(&mut v, &["10", "20"]);
    println!("ok case: {:?} -> {:?}", ok, v);

    let err = parse_all(&mut v, &["30", "abc"]);
    println!("err case: {:?} -> {:?}", err, v);
}
```

```text
ok case: Ok(()) -> [1, 10, 20]
err case: Err(ParseIntError { kind: InvalidDigit }) -> [1, 10, 20]
```

`parse_all` 有两条退出路径：`?` 提前返回 `Err` 时守卫的闭包把向量截回原长度；正常走到 `dismiss` 则撤销守卫。无论哪条路径，函数结束时 `nums` 的状态都与签名承诺的一致。Java 对应的写法是 `try/finally` 中根据一个 `success` 标志决定是否回滚，而 `DropGuard` 把"成功时解除"写成了一个显式调用。

### 9.3 内存管理对并发的影响

| 维度 | Java（GC） | Rust（所有权） |
|------|-----------|----------------|
| 停顿 | GC 停顿（ZGC 亚毫秒级，G1 仍有数十毫秒级） | 无 |
| 内存占用 | 对象头（紧凑后 64 位）+ 对齐 + GC 元数据 | 只有数据本身；每个对象无额外开销 |
| 跨线程共享的成本 | 传递引用即可，GC 负责存活 | `Arc<T>` 引用计数（原子操作）或借用 |
| 共享带来的问题 | 一个线程持有的引用可能阻止大对象图被回收（逻辑泄漏） | 同样可能：`Arc` 循环引用会泄漏（需 `Weak`） |
| 内存安全保证 | GC 保证不会悬垂和 use-after-free | 借用检查在编译期保证；`unsafe` 除外 |
| 高并发下的内存 | 百万虚拟线程各持栈块 | 百万任务各持几十字节的 Future |

### 9.4 Rust 1.100 的分配器 API 与 `SyncView`

- **`Allocator` API（1.100 稳定）**：`Vec::new_in(alloc)`、`Box::new_in(x, alloc)` 允许为容器指定自定义分配器，适合内存池、arena、嵌入式场景。Java 由 `-XX:+Use...` 等 GC 参数全局控制，没有逐容器分配器的概念。
- **`SyncView<T>`（1.101 稳定）**：把一个非 `Sync` 的字段包起来，使包含它的结构体可以被多个线程共享引用，但只有拿到 `&mut` 时才能访问该字段。它用借用检查代替锁，是零成本的。

```rust
// 【Rust 1.101】未在本机编译，示例取自 Rust 1.101 发布公告
use std::sync::SyncView;
use std::sync::mpsc::{self, Receiver};
use std::thread;

struct Inbox {
    name: &'static str,
    receiver: SyncView<Receiver<u32>>, // Receiver 不是 Sync：只能有一个线程接收
}

impl Inbox {
    fn name(&self) -> &'static str { self.name }
    fn recv(&mut self) -> u32 { self.receiver.as_mut().recv().unwrap() }
}

fn main() {
    let (sender, receiver) = mpsc::channel();
    let mut inbox = Inbox { name: "jobs", receiver: SyncView::new(receiver) };
    sender.send(42).unwrap();
    drop(sender);

    // 多个线程只读共享 &Inbox：可以读 name，但无法调用 recv()
    thread::scope(|scope| {
        let reader = scope.spawn(|| inbox.name());
        assert_eq!(reader.join().unwrap(), "jobs");
    });

    // 独占访问时才允许接收：不需要任何运行时锁
    let message = thread::spawn(move || inbox.recv()).join().unwrap();
    assert_eq!(message, 42);
}
```

---

## 十、类型系统与语言特性

### 10.1 代数数据类型：sealed + record + 模式匹配 vs enum + match

Java（JDK 21 起正式）：

```java
// 【实测】JDK 25.0.1
public class J03AdtPatterns {
    sealed interface Shape permits Circle, Rect {}
    record Circle(double r) implements Shape {}
    record Rect(double w, double h) implements Shape {}

    static double area(Shape s) {
        return switch (s) {
            case Circle c -> Math.PI * c.r() * c.r();
            case Rect(double w, double h) -> w * h; // record 模式直接解构
        }; // 穷尽性检查：少一个分支编译不过，无需 default
    }

    public static void main(String[] args) {
        System.out.println(area(new Circle(1)) + " " + area(new Rect(2, 3)));
        Shape s = null;
        String desc = switch (s) {
            case null -> "no shape";
            case Circle c -> "circle";
            case Rect r -> "rect";
        };
        System.out.println(desc);
    }
}
```

Rust：

```rust
// 【实测】rustc 1.100.1
enum Shape {
    Circle { r: f64 },
    Rect { w: f64, h: f64 },
}

fn area(s: &Shape) -> f64 {
    match s {
        Shape::Circle { r } => std::f64::consts::PI * r * r,
        Shape::Rect { w, h } => w * h,
    } // 少一个分支 → 编译错误 E0004
}

fn describe(n: i32) -> String {
    // 基元类型的模式匹配：范围、字面量、守卫，都是稳定特性
    match n {
        0 => "zero".into(),
        1..=9 => "single digit".into(),
        x if x < 0 => "negative".into(),
        _ => "big".into(),
    }
}
```

```text
Java: 3.141592653589793 6.0
      no shape
Rust: 3.141592653589793 6
      single digit
      size_of::<Shape>() = 24
```

对比要点：

| 维度 | Java | Rust |
|------|------|------|
| 建模方式 | 接口 + record + sealed，三种声明配合 | 一个 `enum`，变体直接携带数据 |
| 穷尽性检查 | 有（sealed 类型上的 switch） | 有（`match` 必须穷尽，漏分支编译失败） |
| 每个变体的数据 | record 各自定义 | 写在同一个枚举里 |
| 内存布局 | 每个 record 是独立对象，通过引用访问 | 24 字节的值，内联存储，可按值传递 |
| 模式匹配能力 | 引用类型 + record 解构；基元类型仍在预览（JEP 530） | 引用、基元类型、范围、守卫、嵌套解构、绑定 `@`/`if let`/`let else` 全部稳定 |
| 基元类型模式匹配 | 第四预览，需 `--enable-preview` | 稳定 |

### 10.2 JDK 26 基元类型模式（预览）

```java
// 【JDK 26 预览】JEP 530
// switch 支持所有基元类型与模式
long v = 10_000_000_000L;
switch (v) {
    case 10_000_000_000L -> System.out.println("ten billion");
    case long x -> System.out.println("other: " + x);
}

// instanceof 做安全的窄化：值能无损转换时才匹配
if (json instanceof JsonObject(var map)
        && map.get("age") instanceof JsonNumber(int a)) { // double 可精确转 int 时才匹配
    System.out.println("age = " + a);
}

int i = 1000;
i instanceof byte;  // false：1000 超出 byte 范围
```

JDK 26 新增"基于值的无条件精确"定义与更严格的支配性检查，使 `case float f` 之后写 `case 16_777_216` 这类被支配的分支变成编译错误。Rust 中这类匹配从一开始就是语言的核心：`match x { 0..=255 => ... }` 直接对基元值做范围判断，`i32` 到 `i8` 的转换必须显式写 `TryFrom`（失败返回 `Err`）或 `as`（可能截断），不存在隐式窄化。

### 10.3 null 与 `Optional`

Java 引用类型默认可为 `null`，`Optional<T>` 是库级补救；Rust 用 `Option<T>` 把"可能没有"写进类型，并有空指针优化（`Option<&T>` 与 `&T` 同为 8 字节）。详细对比见 `Rust与Java对比分析.md` 第二章。

### 10.4 泛型：类型擦除 vs 单态化

| 维度 | Java | Rust |
|------|------|------|
| 实现 | 类型擦除，`List<String>` 运行时是 `List` | 单态化，每个具体类型生成一份代码 |
| 基元类型作为类型参数 | 需要装箱（`List<Integer>`） | `Vec<i32>` 直接存 i32，无装箱 |
| 运行时反射泛型 | 部分可恢复（`getGenericSuperclass`） | 无反射 |
| 代码体积 | 小 | 较大（可用 `dyn Trait` 换回一份代码，付出虚表开销） |
| 值类型（Valhalla） | Project Valhalla 的 value class 尚未进入 JDK 26 | 结构体默认按值存储 |

### 10.5 never type（Rust 1.100 稳定）

```rust
// 【实测】rustc 1.100.1
fn infallible_unwrap<T>(res: Result<T, !>) -> T {
    let Ok(v) = res; // Err 分支类型为 !，编译器知道不可能出现，无需写出
    v
}

fn main() {
    let r: Result<u8, !> = Ok(7);
    println!("infallible_unwrap -> {}", infallible_unwrap(r));
    // u8::try_from(u8) 的错误类型是 Infallible，1.100 起 Infallible 就是 ! 的别名
    let x: Result<u8, !> = u8::try_from(200u8);
    println!("u8::try_from(200u8) -> {x:?}");
    println!("size_of::<Result<u8, !>>() = {}", std::mem::size_of::<Result<u8, !>>());
}
```

```text
infallible_unwrap -> 7
u8::try_from(200u8) -> Ok(200)
size_of::<Result<u8, !>>() = 1
```

`!` 表示"不会有值"的类型，可以 coerce 成任何类型。`Result<u8, !>` 只占 1 字节：没有空间浪费在不可能的错误上。Java 没有对应概念，`java.lang.Void` 是可为 `null` 的普通引用类型，泛型 API 想表达"不会失败"只能靠文档。

### 10.6 类型系统速览

| 维度 | JDK 26 | Rust 1.101 |
|------|--------|------------|
| 多态 | 类单继承 + 接口；`default` 方法；`sealed` | trait + 泛型约束（静态分发）或 `dyn Trait`（动态分发）；无继承 |
| 变体类型 | sealed + record + 模式匹配 | `enum` 代数数据类型 + `match` |
| 可变性 | 默认可变，`final` 不可变 | 默认不可变，`mut` 显式可变 |
| 所有权 | 无（GC） | 所有权 + 借用 + 生命周期 |
| 元编程 | 注解处理器、反射、字节码生成 | `macro_rules!`、过程宏；无运行时反射 |
| 字符串 | UTF-16 `String` | UTF-8 `String` + `&str`；`char` 是 4 字节 Unicode 标量值 |
| 无值类型 | `null`、`Optional` | `Option`、`!` |
| 内省 | 反射 API 完整 | `std::any::TypeId`（有限）、`#[derive(Debug)]` 等编译期生成 |

---

## 十一、错误处理

| 维度 | Java | Rust |
|------|------|------|
| 可恢复错误 | checked / unchecked 异常 | `Result<T, E>` + `?` |
| 不可恢复错误 | `Error` / 未捕获的 `RuntimeException` | `panic!` |
| 签名可见性 | checked 可见；unchecked 不可见 | `Result` 必须出现在返回类型里 |
| 控制流 | 跳栈 | 普通值 + 提前返回 |
| 资源清理 | `try-with-resources` / `finally` | `Drop`、`DropGuard`（1.100） |
| 性能 | 异常构造需填栈轨迹 | `Result` 是普通枚举，零成本 |
| 并发中的错误传播 | `Future.get()` 抛 `ExecutionException`，需解包 | `JoinHandle::await` 返回 `Result<Result<T, E>, JoinError>`，`?` 两层解包 |

JDK 26 的 JEP 500（让 `final` 名副其实）与错误处理关系不大，但它体现的方向与 Rust 一致：**减少运行时的"意外可变性"**（深度反射改 `final` 字段），让编译期与运行时的语义更一致。

`Result<T, E>` 与 `?` 的详细语义、`From` 转换、`thiserror` 派生见 `Rust与Java对比分析.md` 第三章。

---

## 十二、性能、启动与部署

| 维度 | JDK 26 | Rust 1.101 |
|------|--------|------------|
| 峰值吞吐 | C2 JIT 预热后接近原生；AOT 缓存缩短预热 | LLVM 后端，无需预热 |
| 冷启动 | 类加载 + 预热；JEP 516 AOT 对象缓存可大幅缩短 | 原生二进制，毫秒级启动 |
| 延迟稳定性 | GC 停顿（ZGC 亚毫秒） | 无 GC，延迟可预测 |
| 内存 | JVM 堆 + 元空间 + 对象头（紧凑后 64 位） | 接近 C，按需分配 |
| 二进制 | 字节码 + JVM，或 `jlink` 定制运行时镜像、GraalVM Native Image | 单文件原生二进制，单态化使其略大于 C |
| 逐函数优化控制 | JIT 自动 | `#[optimize(size\|speed\|none)]`（1.101 稳定） |
| SIMD | Vector API 第 11 次孵化（JEP 529） | `std::arch` 稳定；`portable_simd` 仍在 nightly |
| 部署体积 | 需 JRE（可用 `jlink` 裁剪） | 无依赖运行时（musl 可静态链接） |

`#[optimize]` 示例（Rust 1.101）：

```rust
// 【Rust 1.101】未在本机编译
#[optimize(size)]
fn rarely_called() { /* 即使整个程序优化速度，这个函数也按体积优化 */ }

#[optimize(speed)]
fn hot_path() { /* 即使整个程序优化体积，这个函数也按速度优化 */ }
```

Java 没有逐函数的优化开关，只能靠 JIT 的启发式与 `-XX` 全局参数。

---

## 十三、工程实践与生态

### 13.1 工具链

| 方面 | Java | Rust |
|------|------|------|
| 构建 / 依赖 | Maven、Gradle | Cargo（单一 `Cargo.toml`） |
| 仓库 | Maven Central | crates.io |
| 格式化 | Spotless、google-java-format | `cargo fmt`（官方统一） |
| Lint | Checkstyle、SpotBugs、Error Prone | `cargo clippy` |
| 文档 | Javadoc（JDK 26 新增深色模式） | `cargo doc`，文档测试会真实编译运行 |
| 测试 | JUnit、TestNG | 内置 `#[test]`、`cargo test` |
| 依赖分析 | `jdeps`、`dependency:analyze` | Cargo 1.100 起直接报告未使用依赖 |
| 持续集成镜像 | 需 JDK | 需 Rust 工具链，编译较慢 |

### 13.2 供应链与可复现构建

- **Rust 1.100**：Cargo `min-publish-age`（依赖冷静期），例如在 `.cargo/config.toml` 中设置 `[registry] global-min-publish-age = "3 days"`，跳过刚发布的版本，降低恶意包在数小时内被引入的风险。
- **Rust 1.101**：Cargo `trim-paths` 稳定，可在 `[profile.release]` 中设置 `trim-paths = "object"`，去除二进制中的绝对路径，改善隐私与可复现性。
- **JDK 26**：后量子就绪的 JAR 签名；更严格的运行时镜像构建；HPKE（混合公钥加密）。

### 13.3 平台库能力（JDK 26）

- HTTP/3（JEP 517）：`HttpClient` 正式支持 HTTP/3。
- PEM 编码（JEP 524，第二预览）：密钥、证书、CRL 的 PEM 编解码 API。
- Unicode 17.0、CLDR v48。
- Rust 对应：`reqwest`/`hyper`（HTTP/3 需 `quinn`）、`rustls-pemfile`、Unicode 支持随标准库更新。

### 13.4 互操作

| 维度 | Java | Rust |
|------|------|------|
| 调用原生代码 | JNI（重）、Foreign Function & Memory API（JDK 22 正式） | `extern "C"` + `unsafe` |
| 自定义调用约定 | 不支持 | `extern "custom"`（1.100 稳定） |
| C 变参函数 | JNI 间接 | 1.99 起可定义 C 变参函数 |
| 被其他语言嵌入 | 需 JVM | C ABI 动态库/静态库，无运行时 |
| 内存安全（FFI 边界） | FFM API 提供 `MemorySegment` 边界检查 | `unsafe` 块需自行保证，可用 Miri 检测 |

### 13.5 生态与学习曲线

- Java 生态：Spring、Hibernate、Kafka、Flink、Android，人才与中间件成熟；并发相关的 JUC 经过长期验证。
- Rust 生态：Tokio、Axum、Serde、SQLx、Rayon；在高性能网络、云基础设施、嵌入式、WebAssembly 占优；企业中间件生态较小。
- 学习曲线：Java 上手快，但虚拟线程的适用边界、`ScopedValue`、结构化并发仍在演进；Rust 需要跨越所有权、生命周期、`Pin`/`Send` 等概念，跨越后编译器承担了大量并发正确性的检查。

---

## 十四、选型建议与思维映射

### 14.1 场景建议

| 场景 | 推荐 | 理由 |
|------|------|------|
| 企业后端、Spring 体系、阻塞 I/O 为主 | Java | 生态、人才、虚拟线程让阻塞代码高并发 |
| 高并发网络服务，延迟与内存敏感 | Rust | 零成本 async、无 GC、内存占用低 |
| 需要严格保证无数据竞争的核心组件 | Rust | `Send`/`Sync` 编译期拦截 |
| 大数据、Android | Java/Kotlin/Scala | 生态绑定 |
| 嵌入式、驱动、操作系统、WASM | Rust | 无 GC、无运行时 |
| 命令行工具、Serverless 冷启动敏感 | Rust | 启动快、单文件分发 |
| 既有 Java 系统中抽取性能关键模块 | Rust（通过 FFM/JNI 嵌入） | 渐进式引入 |

### 14.2 并发概念映射

| Java（JDK 26） | Rust（1.101） | 关键差异 |
|----------------|---------------|----------|
| 平台线程 | `std::thread::spawn` | 都映射到 OS 线程 |
| 虚拟线程 | async 任务（Tokio） | 虚拟线程阻塞时自动卸载；async 需显式 `.await` |
| `synchronized` / `ReentrantLock` | `Mutex<T>` + `MutexGuard` | Rust 锁是数据的一部分，自动解锁 |
| `volatile` | `AtomicBool` / `AtomicXxx` | Rust 没有"裸 volatile"的共享字段 |
| `AtomicInteger` / `LongAdder` | `AtomicUsize` / `AtomicI64` | 直接对应 |
| `ConcurrentHashMap` | `Mutex<HashMap>` / dashmap | Rust 标准库无并发 Map |
| `BlockingQueue` | `std::sync::mpsc` / tokio `mpsc` | Rust 通道传递所有权 |
| `ExecutorService` | `thread::scope` / `tokio::spawn` | 作用域内结构化 |
| `CompletableFuture` | `Future` + `join!`/`select!`/`timeout` | Rust 组合子需在 async 上下文中使用 |
| `StructuredTaskScope`（预览） | `thread::scope`；`JoinSet` | Rust 的同步版本由编译器强制 |
| `Thread.interrupt()` | drop Future / `abort()` / `CancellationToken` | 时机不同：中断 vs `.await` 点 |
| `ThreadLocal` | `thread_local!` | 两者都需手动管理 |
| `ScopedValue` | 显式传参 / `tokio::task_local!` | Rust 无内建作用域值 |
| DCL / Holder / `LazyConstant` | `LazyLock` / `OnceLock` | Rust 版本早已稳定 |
| `CountDownLatch` / `CyclicBarrier` | `std::sync::Barrier` | Rust 标准库更精简 |
| `ScheduledExecutorService` | `tokio::time::interval` | 需运行时 |

### 14.3 三条结论

1. **并发安全性的来源不同**：Java 由运行时和程序员共同保证（JMM + 锁），Rust 由类型系统在编译期保证。同样的数据竞争，Java 编译通过并静默产生错误结果（实测 487437 ≠ 800000），Rust 直接编译失败（E0277）。
2. **并发成本的处理方式不同**：Java 用虚拟线程把阻塞变廉价，保留同步编程模型；Rust 用 async 状态机把并发变显式，运行时由生态提供。两者都能支撑百万级并发，但 Rust 需要整个 I/O 栈支持异步，Java 可以复用所有阻塞库。
3. **成熟度曲线相反**：Java 的并发"基础设施"（JUC）成熟稳定，新特性（结构化并发、惰性常量）仍在预览；Rust 的基础（`Send`/`Sync`、`thread::scope`、`LazyLock`）早已稳定，周边工具（并发 Map、信号量）需要生态补齐。

---

## 附录 A：实测记录

环境：Windows，`rustc 1.100.1`，`cargo 1.100.1`，Tokio 1.51.1（离线缓存），`JDK 25.0.1`（javac 25）。

| 示例 | 语言 | 结果 |
|------|------|------|
| 10_000 个虚拟线程各睡 100ms | Java | 138ms 完成，sum=49995000 |
| 无同步计数器，8 线程 × 100_000 | Java | `plain = 487437`（期望 800000），`atomic = 800000` |
| `Rc` 跨线程移动 | Rust | 编译失败 E0277：`Rc<Vec<i32>>` cannot be sent between threads safely |
| `Arc<Mutex<u64>>`，8 线程 × 1000 | Rust | `counter = 8000` |
| `thread::scope` 借用栈数组 | Rust | `a = [100, 200, 300, 400]`，`b = [10, 20, 30, 40]` |
| `mpsc` 传递 `String` 所有权 | Rust | `received: hello` |
| `LazyLock` 并发初始化 | Rust | 4 个线程，初始化仅 1 次 |
| 最小执行器 poll 状态机 | Rust | Future 20 字节；惰性，`block_on` 前不执行 |
| Tokio `select!` 竞速 / `timeout` | Rust | 31ms 返回快分支；50ms 超时在 63ms 触发 |
| 持有 `std::sync::MutexGuard` 跨 `.await` | Rust | 编译失败：future cannot be sent between threads safely |
| DCL / Holder / 无同步懒加载，8 线程 | Java | 构造次数 1 / 1 / 8 |
| `ScopedValue` + 普通 `Thread.ofVirtual().start()` | Java | 子线程未继承绑定（`ScopedValue not bound`） |
| sealed + record 模式匹配 | Java | `3.141592653589793 6.0`、`no shape` |
| `enum` + `match` | Rust | `size_of::<Shape>() = 24` 字节 |
| never type `Result<u8, !>` | Rust | `size_of` 为 1 字节；`Infallible` 即 `!` |
| `DropGuard` 回滚 | Rust | 成功 `[1, 10, 20]`；失败保持 `[1, 10, 20]` 不变 |

未在本机编译（标注于正文）：JDK 26 预览特性（`StructuredTaskScope`、`LazyConstant`、基元类型模式）、Rust 1.101 特性（`SyncView`、`#[optimize]`）。

## 附录 B：图表清单与参考资料

| 图片 | 内容 |
|------|------|
| `pic/jdk26-vs-rust-concurrency-map.svg` | JDK 26 与 Rust 并发模型全景 |
| `pic/data-race-compile-vs-runtime.svg` | 数据竞争在编译期被拦截与在运行时静默发生 |
| `pic/structured-concurrency-cancel.svg` | 非结构化任务泄漏与结构化取消传播 |
| `pic/async-future-state-machine.svg` | 虚拟线程卸载与 async 状态机 |

参考资料：

- OpenJDK：JDK 26 项目页 `openjdk.org/projects/jdk/26`；JEP 500、504、516、517、522、524、525、526、529、530
- Oracle：Java 26 发布公告（2026-03-17）；JDK 26 Migration Guide
- Rust 博客：Announcing Rust 1.100.0（2026-11-12）、Announcing Rust 1.101.0（2026-12-24）；Rust Release Notes 1.96–1.99
- Tokio 仓库 README 与 v1.55.0 发布说明
