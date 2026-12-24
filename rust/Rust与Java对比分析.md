# Rust 与 Java 语言全面对比分析

> 面向有 Java 背景、正在系统学习 Rust 的开发者。重点回答两个问题：
> **Java 的 `null` 场景在 Rust 里怎么办？Java 的异常场景在 Rust 里怎么办？**
> 并在此基础上，对两种语言的设计哲学、类型系统、内存管理、并发、性能与工程实践做全面对比。
>
> 版本背景（2026-12）：Rust 1.100.1 / Edition 2024；Java 25 LTS（2025-09 发布）与 JDK 27（2026-09 发布的特征版本，非 LTS）。
> 下文涉及 Java 新特性时以 Java 21/25 为参照。

## 目录

- [一、总览：两种语言在解决什么问题](#一总览两种语言在解决什么问题)
- [二、NULL 场景：Java 的 null 与 Rust 的 Option&lt;T&gt;](#二null-场景java-的-null-与-rust-的-optiont)
- [三、异常场景：Java 的 throw/catch 与 Rust 的 Result&lt;T, E&gt; / panic!](#三异常场景java-的-throwcatch-与-rust-的-resultt-e--panic)
- [四、内存管理：GC 与所有权](#四内存管理gc-与所有权)
- [五、类型系统：擦除泛型与单态化、继承与 trait](#五类型系统擦除泛型与单态化继承与-trait)
- [六、并发模型：共享内存与所有权](#六并发模型共享内存与所有权)
- [七、性能、启动与资源占用](#七性能启动与资源占用)
- [八、工程实践：工具链、生态与学习曲线](#八工程实践工具链生态与学习曲线)
- [九、优劣总结与选型建议](#九优劣总结与选型建议)
- [十、Java 开发者的思维转换清单](#十java-开发者的思维转换清单)

---

## 一、总览：两种语言在解决什么问题

一句话概括差异：

- **Java 的口号是"一次编写，到处运行"**：用虚拟机（JVM）托管一切——内存回收、异常传播、动态分派、运行时反射。开发者写的是"对运行时下达指令"的代码。
- **Rust 的口号是"安全、快速、并发"**：没有虚拟机、没有 GC，用**类型系统和编译期检查**把 Java 在运行时才发现的问题（`NullPointerException`、数据竞争、资源泄漏）提前到编译期。开发者写的是"编译器能证明正确"的代码。

![两种语言的设计哲学对比](pic/rust-java-philosophy.svg)

### 1.1 核心差异速览

| 维度 | Java | Rust |
|------|------|------|
| 编译产物 | 字节码 `.class`，跑在 JVM 上 | 原生机器码，直接跑在 OS 上 |
| 内存管理 | GC 自动回收（G1 / ZGC / Shenandoah） | 所有权 + 借用 + `Drop`，编译期确定析构点 |
| 空值 | 引用类型可为 `null`，运行时 NPE | 无 `null`，用 `Option<T>` 在类型里表达"可能没有" |
| 错误处理 | `try/catch/finally` + checked/unchecked 异常 | `Result<T, E>` 作普通值 + `?` 传播；`panic!` 仅用于不可恢复错误 |
| 类型系统 | 泛型**类型擦除**；类**单继承** + 接口多实现 | 泛型**单态化**；无继承，用 trait + 组合 |
| 并发 | 共享内存 + 锁；JDK 21 起有虚拟线程 | 所有权/`Send`/`Sync` 编译期保证；消息传递 + async/await |
| 运行时 | 厚重（JVM、GC、JIT、类加载器） | 极薄（标准库 + 可选的 async runtime） |
| 启动/内存 | 启动慢（JIT 预热），堆内存占用高 | 启动极快，内存占用接近 C |
| 典型领域 | 企业后端、Android、大数据、Android/云原生 | 系统编程、嵌入式、浏览器引擎、云基础设施、高性能服务 |

### 1.2 一个"哲学试金石"

同样写一个"可能失败"的解析函数，两种语言的默认反应完全不同：

```java
// Java：成功返回值，失败"跳出"正常控制流
int parsePort(String s) {
    return Integer.parseInt(s); // 失败时抛 NumberFormatException
}
// 调用方"看不出"这个函数可能失败——除非读文档或 IDE 提示
```

```rust
// Rust：失败是返回值的一部分，签名就是文档
fn parse_port(s: &str) -> Result<u16, String> {
    let n: u32 = s.parse().map_err(|_| format!("不是数字: {s}"))?;
    if n > 65535 { return Err("超出范围".into()); }
    Ok(n as u16)
}
// 调用方拿到 Result，编译器逼你处理它（Result 带 #[must_use]）
```

Java 把"异常"当作**另一条控制流通道**；Rust 把"失败"编码成**普通数据类型**。后面两章会详细展开这个差异为什么是 NULL 与异常问题的根源。

---

## 二、NULL 场景：Java 的 null 与 Rust 的 Option&lt;T&gt;

### 2.1 Java 的 `null`：一个运行时"漏洞"

Java 里**所有引用类型的默认值都是 `null`**，你可以把 `null` 赋给任何对象引用、任何容器、任何方法参数：

```java
String name = null;                 // 合法
List<String> list = new ArrayList<>();
list.add(null);                     // 合法
User user = findUser(id);           // 可能返回 null，签名上看不出来
System.out.println(user.getName()); // 运行时可能 NullPointerException
```

问题的本质：**`null` 不在类型系统里**。类型 `String` 的意思是"这里要么是字符串，要么是 null"，但你无法从 `String` 这个拼写看出来。于是：

1. **每个引用都隐含一个"可能为空"的状态**，但编译器不检查；
2. 空指针错误只在**运行时**炸，且常在离真正出错点很远的地方（取出来放半天后才用）；
3. 为了防它，代码里布满 `if (x != null)` 或 `Objects.requireNonNull`，仍然防不住遗漏。

Tony Hoare（null 引用的发明者）称之为"十亿美元的错误"。

Java 的补救措施及其局限：

| 方案 | 说明 | 局限 |
|------|------|------|
| `Optional<T>`（Java 8） | 用容器表达"可能为空"，鼓励 `map/flatMap/orElse` | 只是**库类**，不是语言强制；`Optional` 本身还能是 `null`；可序列化性、性能开销曾被诟病 |
| `@Nullable` / `@NonNull` 注解（JSR-305、Checker Framework、IDE 注解） | 静态分析工具据此警告 | 注解不是类型系统的一部分，不同工具规则不同，无编译器强制力 |
| 空对象模式 / `Objects.requireNonNull` | 手动防御 | 依赖人自觉 |

### 2.2 Rust 的方案：把"可能没有"写进类型

Rust **没有 `null`**。取而代之的是标准库的枚举：

```rust
pub enum Option<T> {
    None,
    Some(T),
}
```

关键机制是：**想表达"可能没有"，类型就必须写成 `Option<T>`；想拿到里面的 `T`，就必须先处理 `None` 分支**。编译器会穷尽性检查（`match` 必须覆盖所有分支）。

```rust
fn find_user(id: u32) -> Option<String> {
    if id == 1 { Some(String::from("Alice")) } else { None }
}

// 方式一：match 穷尽处理，编译器保证你不会漏掉 None
let name = match find_user(7) {
    Some(name) => name,
    None => String::from("anonymous"),
};

// 方式二：? 在返回 Option 的函数里传播 None
fn greet(id: u32) -> Option<String> {
    let name = find_user(id)?; // None 时直接 return None
    Some(format!("Hello, {name}"))
}

// 方式三：组合子一行搞定
let len = find_user(1).map(|n| n.len()).unwrap_or(0);
```

![Java null 与 Rust Option 的处理流程对比](pic/java-null-vs-rust-option.svg)

### 2.3 不会"为了安全而付出性能代价"

很多 Java 开发者会担心："每次都包一层 `Option`，是不是要额外分配对象？" 答案是**不会**，Rust 做了两项关键优化：

1. **`Option<T>` 是枚举，不是堆对象**：`Some(T)` 直接内联存储 `T`，`None` 只占一个判别位；
2. **空指针优化（NPO, niche optimization）**：当 `T` 本身有"不可能出现的位模式"时，编译器复用它来表示 `None`。指针类型永远不会是 0，于是 `Option<&T>` 和 `&T` 大小完全相同。

本机实测（rustc 1.100.1，64 位）：

```text
size_of::<&u64>()                 = 8
size_of::<Option<&u64>>()         = 8   ← 与裸引用一样大，None 用 0 表示
size_of::<Option<Box<u64>>>()     = 8   ← Box 同样享受 NPO
size_of::<Option<Option<&u64>>>() = 16  ← 嵌套后没有第二个"空位"可借，恢复 8+8
```

也就是说：**Rust 底层其实也用了 0 来表示"没有"，但这一步是编译器做的优化，不是你手写 `null`**。你写的代码里没有裸空值，编译器帮你保留了这个表示技巧，同时提供了类型安全。

进一步：`if let Some(x) = opt`、`let Some(x) = opt else { return }`、`unwrap_or_else(...)` 等语法让"处理 None"只占一行；`unwrap()` / `expect()` 则是"我确信这里一定有值"的显式声明——出错时 `panic!`，比 Java 的 NPE 发生得更早、信息更明确。

### 2.4 NULL 场景优劣对比

| 方面 | Java `null` | Rust `Option<T>` |
|------|-------------|------------------|
| 空值是否可见于类型 | 否，`String` 也可能是 null | 是，`Option<String>` 明确可能为空 |
| 空值错误何时暴露 | 运行时 NPE，可能在远处 | 编译期要求处理 `None`；`unwrap` 失败当场 panic |
| 代码噪音 | 到处 `if (x != null)` 且仍会漏 | `match` / `if let` / `?` / 组合子，漏分支直接编译不过 |
| 性能 | `null` 检查运行时做；`Optional` 有装箱倾向 | NPO 零额外空间；枚举解构零成本 |
| 与生态互通 | 天然（所有库都用 null） | 需显式转换（如 `Option<NonNull<T>>` 用于 FFI、数据库映射层手工转换） |
| 学习/迁移成本 | 低（习惯已久） | 中（要改变"所有引用都可能为空"的建模习惯） |

**Java 的优势**：生态中大量 API 以 null 为约定（JPA 实体、JSON 反序列化、Spring），迁移成本为零；表达"我现在还没初始化"很顺手。

**Rust 的优势**：把一类高频运行时崩溃变成编译错误；函数签名自带"是否可能为空"的文档；NPO 让安全不花额外内存。

> **注意**：Rust 只是消灭了**安全代码里的 `null`**。`std::ptr::null()`、裸指针 `*const T` 仍然存在，但只能在 `unsafe` 里解引用——这是把风险圈进明确标注的区域，而不是让它散布在每个引用里。

---

## 三、异常场景：Java 的 throw/catch 与 Rust 的 Result&lt;T, E&gt; / panic!

这是第二个重点问题。Rust 没有 `try/catch` 式异常，但不是"不能处理错误"，而是**把错误分成两类，分别用不同机制**。

![Java 异常与 Rust 错误模型对比](pic/java-exception-vs-rust-result.svg)

### 3.1 Java 的异常模型

Java 用 `Throwable` 体系，分三大类：

```java
// 1. checked exception：编译器强制你声明或捕获
String read(File f) throws IOException { ... }

// 2. unchecked exception（RuntimeException 及子类）：不强制，运行时炸
int i = Integer.parseInt("abc"); // NumberFormatException

// 3. Error：JVM 级严重错误（OutOfMemoryError 等），通常不捕获
try {
    String s = read(file);
} catch (IOException e) {
    log.error("读取失败", e);
} finally {
    close(resource); // finally 保证清理
}
```

特点：
- 异常是**控制流之外的第二条通道**：`throw` 立即跳出当前栈帧，沿调用栈向上找 `catch`；
- checked exception 用 `throws` 在签名里声明，调用方**必须**处理或继续上抛——本意是好的；
- `finally` 保证清理逻辑执行（Java 7 起 `try-with-resources` 简化）；
- 构造异常对象要填栈轨迹（`fillInStackTrace`），在高频失败路径上有成本。

### 3.2 Rust 的两分法：可恢复 vs 不可恢复

Rust 没有"异常"这个统一概念，而是：

| 错误类别 | Java 对应 | Rust 机制 | 含义 |
|----------|-----------|-----------|------|
| 可恢复错误（预期内的失败：文件不存在、解析失败、网络超时） | checked exception | `Result<T, E>` 返回值 + `?` | 这是**正常业务流程的一部分**，调用函数必须显式处理 |
| 不可恢复错误（程序 bug、不变量被破坏：数组越界、断言失败） | unchecked exception / Error | `panic!` | 程序已进入无法继续的状态，默认展开栈并终止线程 |
| 极少数需要跨 panic 边界恢复的场景 | `catch (Throwable)` | `catch_unwind`（不推荐做常规控制流） | 常用于 FFI 边界、测试框架，防止 panic 越过 ABI |

`Result<T, E>` 的定义和 `Option` 一样朴素：

```rust
pub enum Result<T, E> {
    Ok(T),
    Err(E),
}
```

### 3.3 同一个场景的写法对比

**场景：读取配置文件并解析端口，任何一步失败都要向上传播。**

Java（checked exception）：

```java
int port() throws IOException, NumberFormatException {
    String text = Files.readString(path);        // 可能抛 IOException
    return Integer.parseInt(text.trim());        // 可能抛 NumberFormatException
}
// 调用链每一层都要 throws，或者捕获；异常类型散落在各层签名和 catch 块里
```

Rust（`Result` + `?`）：

```rust
use std::fs;
use std::num::ParseIntError;

#[derive(Debug)]
enum ConfigError {
    Io(std::io::Error),
    Parse(ParseIntError),
    OutOfRange(u32),
}
impl From<std::io::Error> for ConfigError {
    fn from(e: std::io::Error) -> Self { Self::Io(e) }
}
impl From<ParseIntError> for ConfigError {
    fn from(e: ParseIntError) -> Self { Self::Parse(e) }
}

fn port(path: &str) -> Result<u16, ConfigError> {
    let text = fs::read_to_string(path)?;      // ? 自动 From::from 转换错误类型
    let n: u32 = text.trim().parse()?;          // 同上
    if n > 65535 { return Err(ConfigError::OutOfRange(n)); }
    Ok(n as u16)
}
```

Rust 这里的三个关键收益：

1. **签名即文档**：`-> Result<u16, ConfigError>` 明确告诉调用者"会失败，失败类型是 ConfigError"，不像 Java 未声明的 unchecked 异常那样"偷袭"；
2. **`?` 一行传播**：`Err` 时提前返回并自动做 `From` 类型转换，`Ok` 时解包出值——相当于checked exception 的throws + catch 合并，但不会跳出隐藏控制流；
3. **错误是值**：可以存进集合、延迟处理、传给别的函数、单元测试里直接 `assert_eq!`——异常在 Java 里是"事件"，在 Rust 里是"数据"。

本机实测（`?` 传播 + 错误转换）：

```text
parse_port("8080") -> Ok(8080)
parse_port("abc")  -> Err("不是数字: abc")
double("100")      -> Ok(200)     ← ? 在 double 中把 parse_port 的 Err 原样传出
```

### 3.4 `panic!` 与 `catch_unwind`：Rust 的"不可恢复"通道

Rust 也有类似"崩溃"的机制，但要明确它的定位：

```rust
let v = vec![1, 2, 3];
// v[9];        // 越界索引 → panic!（不可恢复，视为 bug）
// v.get(9);    // Option<&i32>，可恢复的"没有这个元素"

panic!("程序不变量被破坏"); // 显式不可恢复错误

// FFI 边界防止 panic 越过 C ABI（panic 越过 extern "C" 是 UB）
let result = std::panic::catch_unwind(|| risky());
```

本机实测：`catch_unwind` 捕获到 panic 后返回 `Err`，`is_err() == true`，但标准错误输出仍会打印 `thread 'main' panicked ...`。这表明 **panic 不是用来写业务流程的**：即使能捕获，也会打印诊断信息，且默认展开栈有成本。Cargo 可用 `panic = "abort"` 让 panic 直接终止进程（更小二进制、无展开开销）。

> **经验规则**：库函数永远返回 `Result` / `Option`，绝不 `panic!`；应用顶层可以用 `unwrap()` / `expect()` 快速失败；`catch_unwind` 只在 FFI 边界或测试框架里用。

### 3.5 异常场景优劣对比

| 方面 | Java 异常 | Rust `Result` / `panic!` |
|------|-----------|--------------------------|
| 失败是否可见于签名 | checked 可见；unchecked 不可见 | `Result<T, E>` 一定可见；`Result` 带 `#[must_use]`，忽略会警告 |
| 控制流 | 隐藏的第二条通道（跳栈） | 普通值 + `?` 早返回，控制流是显式的 |
| 错误类型 | 类继承体系，catch 多态 | 枚举 / 自定义类型，用 `From` / `thiserror` 组合 |
| 强制处理 | checked 强制，unchecked 不强制 | `Result` 强制处理（must_use + 类型） |
| 性能 | 异常构造要填栈轨迹，昂贵 | `Result` 是普通枚举，零成本；panic 用于罕见路径 |
| 清理资源 | `finally` / try-with-resources | `Drop` RAII，作用域结束自动释放 |
| 生态习惯 | 主流框架大量用异常 | 标准库和生态普遍返回 `Result` |
| 学习成本 | 低 | 中（要习惯把失败建模为值，手写错误类型） |

**Java 的优势**：`try/catch/finally` 写起来集中，多层调用不用层层改签名（unchecked 异常尤其方便）；海量框架（Spring / Hibernate）构建在异常之上，生态惯性巨大。

**Rust 的优势**：错误是类型的一部分，调用者无从忽视；`?` 传播简洁且类型安全；没有隐藏控制流，代码可推理性强；`Result` 无栈轨迹开销，错误密集路径更快；`Drop` 让资源清理与错误传播解耦（不需要 finally）。

> **争议点**：Java 的 checked exception 常被批评"污染签名、导致 catch 后什么都不做或重新包装"；Scala/Kotlin 等 JVM 语言已取消 checked exception。Rust 的 `Result` 相当于"强制版 checked exception"，但用类型组合（`From`、枚举、`?`）降低了噪音。代价是写库时要自己设计错误类型（可用 `thiserror` 派生简化）。

---

## 四、内存管理：GC 与所有权

![GC 与所有权/借用对比](pic/java-gc-vs-rust-ownership.svg)

### 4.1 Java：GC 托管

- 对象统一分配在**堆**上，引用是"句柄"；
- GC（G1 默认，低延迟可选 ZGC / Shenandoah）自动判断垃圾并回收；
- 开发者不用手动 `free`，但**失去对析构时点的控制**：`finalize()` 已废弃，清理逻辑要用 `AutoCloseable` + `try-with-resources`；
- 代价：GC 停顿（虽已优化到毫秒级）、额外内存开销（对象头、GC 元数据）、JIT 预热。

### 4.2 Rust：所有权 + 借用 + Drop

三条规则（编译期检查，零运行时成本）：

1. 每个值有且只有一个所有者；
2. 所有者离开作用域，值被 `Drop` 析构（RAII，析构时点**确定**）；
3. 同一时刻，要么多个不可变借用 `&T`，要么恰好一个可变借用 `&mut T`，二者不可共存。

```rust
{
    let mut s = String::from("hello"); // s 拥有堆上的缓冲区
    let r = &mut s;                    // 独占写入权借给 r
    r.push_str(", world");             // 此期间 s 自己都不能用
    // r 最后一次使用后借用结束（NLL）
    println!("{s}");                   // s 恢复访问权
} // s 离开作用域 → String::drop → 释放堆内存，时点确定
```

优势：
- **无 GC 停顿**，延迟可预测；内存占用接近 C；
- 析构时点确定，文件锁、连接、哨兵等资源用 `Drop` 精确管理；
- 借用检查在编译期消除悬垂指针、双重释放、迭代器失效等整类 bug。

代价：
- 学习曲线陡：所有权、借用、生命周期、`Send`/`Sync`；
- 某些图结构/自引用结构需要 `Rc<RefCell<T>>`、`Weak` 或 unsafe 才能表达；
- 原型开发时会被借用检查器"拖慢"，需要重新组织数据结构。

### 4.3 一个直观总结

| 你关心什么 | Java 的答案 | Rust 的答案 |
|-----------|-------------|-------------|
| 谁释放内存？ | GC，在不确定时刻 | 所有者离开作用域，编译期确定 |
| 能悬垂吗？ | 引用可能指向已回收对象？GC 保证不会 | 编译期禁止悬垂引用（E0597） |
| 数据竞争？ | 运行时可能出现，靠程序员 | 编译期 `Send`/`Sync` 拦截 |
| 内存开销 | 对象头 + GC 元数据 | 只有数据本身 + 必要的借用指针 |
| 代价 | GC 停顿、内存占用高 | 学习成本、表达力约束 |

---

## 五、类型系统：擦除泛型与单态化、继承与 trait

### 5.1 泛型：类型擦除 vs 单态化

| | Java | Rust |
|--|------|------|
| 实现方式 | **类型擦除**：`List<String>` 运行时变成 `List<Object>` + 强制转换 | **单态化**：`Vec<String>` 和 `Vec<i32>` 编译成两份不同的机器码 |
| 基本类型 | 泛型只能是对象，要装箱 `Integer` | `Vec<i32>` 直接存 i32，无装箱 |
| 运行时类型信息 | 擦除后丢失（有反射也难拿回） | 编译期全部已知，无反射需求 |
| 二进制体积 | 小（一份代码） | 较大（每个实例类型一份代码） |
| 运行速度 | 有装箱/拆箱与类型转换 | 零成本抽象，可内联 |

### 5.2 复用机制：继承 vs trait

Java 用**类单继承 + 接口多实现**构建类型层次；Rust **没有继承、没有类**，用 `struct` + `impl` + `trait`：

```rust
trait Draw { fn draw(&self); }
struct Button { label: String }
impl Draw for Button { fn draw(&self) { println!("按钮: {}", self.label); } }

// 静态分发：编译期为每个具体类型生成代码
fn render_static<T: Draw>(item: &T) { item.draw(); }

// 动态分发：trait object，类似 Java 接口引用，有虚表开销
fn render_dyn(item: &dyn Draw) { item.draw(); }
```

关键差异：
- Java 的父类既是**类型**又是**实现复用**手段（继承字段和方法）；Rust 把两者拆开：数据复用靠组合/struct，行为复用靠 trait + 默认方法；
- Java 的接口不能有字段（除静态常量），Rust 的 trait 可以有默认方法但无数据；
- Rust 的 trait 有**孤儿规则**（orphan rule）：只能给"本地类型"实现"本地 trait"，避免生态里的实现冲突——Java 的接口实现没有这种全局约束；
- Rust 的 trait bound 是编译期契约，不像 Java 接口有运行时 `instanceof` 检查。

### 5.3 代数数据类型与模式匹配

Rust 的 `enum` 是**代数数据类型（ADT）**，每个变体可以携带不同数据，配合 `match` 做穷尽检查：

```rust
enum Message {
    Quit,
    Move { x: i32, y: i32 },
    Write(String),
}
match msg {
    Message::Quit => println!("退出"),
    Message::Move { x, y } => println!("移动到 {x},{y}"),
    Message::Write(text) => println!("写入 {text}"),
} // 少写一个分支 → 编译不过
```

Java 的 `enum` 只是具名常量集合（虽然可以带字段/方法），没有"每个变体携带不同数据"的能力；Java 21 的 **sealed classes + pattern matching for switch** 补上了类似能力，但仍是较新特性，且语法与生态成熟度不如 Rust 的 `enum`/`match` 自然。

### 5.4 其他类型系统差异

- **类型推断**：Rust 的推断是全局的（函数体内从上下文推），Java 主要靠局部变量 `var`（Java 10+），且仅限局部变量；
- **可变性**：Rust 默认不可变，要改必须 `mut`；Java 默认可变，`final` 才是不可变；
- **零成本抽象**：迭代器、闭包、`impl Trait` 在 Rust 里编译成与手写循环相当的代码；Java 的 Stream API 有装箱与分配成本（虽可通过特化改善）；
- **无反射**：Rust 没有运行时反射，元编程靠宏（`macro_rules!` / 过程宏）；Java 的反射是框架（Spring、Hibernate）的基石，也是其"约定优于配置"的根源。

---

## 六、并发模型：共享内存与所有权

### 6.1 Java：共享内存 + 锁

- 一切对象默认共享可变；线程安全靠 `synchronized`、`volatile`、`java.util.concurrent`、程序员自律；
- `Object` 的等待/通知（`wait/notify`）、`ReentrantLock`、`CompletableFuture`；
- JDK 21 引入**虚拟线程**（Virtual Threads）：轻量线程，由 JVM 调度，大量阻塞 I/O 场景吞吐大幅提升，但共享可变状态的本质没变。

```java
// Java：共享计数器必须加锁
class Counter {
    private int n = 0;
    synchronized void inc() { n++; }
}
```

### 6.2 Rust：类型系统保证的线程安全

- 编译期用 `Send`（可跨线程转移）/`Sync`（可跨线程共享引用）两个标记 trait 约束；不满足的类型（如 `Rc<T>`、`RefCell<T>`）跨线程直接编译不过；
- 默认鼓励**消息传递**（`std::sync::mpsc::channel`）和"移动所有权到线程"；
- 需要共享时用 `Arc<Mutex<T>>` / `Arc<RwLock<T>>` / 原子类型；
- async/await 是语言内置（`Future` trait + `Pin`），但**运行时不在标准库**：生产用 Tokio / async-std；这与 Java 内置线程调度器不同。

```rust
use std::sync::{Arc, Mutex};
use std::thread;

let counter = Arc::new(Mutex::new(0));
let handles: Vec<_> = (0..8).map(|_| {
    let c = Arc::clone(&counter);
    thread::spawn(move || *c.lock().unwrap() += 1)
}).collect();
for h in handles { h.join().unwrap(); }
```

![Java 与 Rust 并发模型对比](pic/java-vs-rust-concurrency.svg)

### 6.3 优劣

| 方面 | Java | Rust |
|------|------|------|
| 数据竞争 | 运行时可能发生，`synchronized` 靠人写 | 编译期 `Send`/`Sync` 拦截 |
| 线程成本 | 平台线程重；虚拟线程很轻（JDK 21+） | OS 线程轻；async 任务更轻，但需第三方 runtime |
| 共享可变 | 默认允许，需手动同步 | 需要显式 `Mutex` / `Arc` / 原子类型 |
| 死锁/锁中毒 | 靠规约与工具检测 | `Mutex` 有 poisoning 机制可观察 |
| 生态成熟 | 并发库极其成熟（JUC） | async 生态强大但多 crate 组合，学习曲线更陡 |

---

## 七、性能、启动与资源占用

| 指标 | Java | Rust |
|------|------|------|
| 峰值吞吐 | JIT 预热后接近原生（C2/GraalVM） | 接近 C/C++，无预热 |
| 冷启动 | 较慢（类加载 + JIT 预热），Serverless 场景是痛点 | 极快，适合 CLI、Serverless、容器冷启动 |
| 延迟稳定性 | GC 停顿（ZGC 已很低，但仍有） | 无 GC，延迟可预测 |
| 内存占用 | JVM 堆 + 元空间 + 对象头，常需 GB 级 | 接近 C，按需分配 |
| 二进制体积 | 小（字节码）+ 必须带 JVM | 单文件原生二进制，略大于 C（单态化） |
| 典型优化 | `-XX` 参数调优，GC 选择 | 编译期优化，LLVM，`release` profile |

> 结论：Java 的性能上限很高，但需要 JVM 调优和预热；Rust 的"默认值"就很好——无需运行时调优即可获得可预测的延迟与低内存占用。

---

## 八、工程实践：工具链、生态与学习曲线

### 8.1 工具链

| 方面 | Java | Rust |
|------|------|------|
| 构建/依赖 | Maven / Gradle（XML/Groovy/Kotlin DSL） | Cargo（TOML，单一配置文件） |
| 包仓库 | Maven Central | crates.io |
| 格式化 | Spotless / Checkstyle | `cargo fmt`（rustfmt，官方统一风格） |
| Lint | Checkstyle / SpotBugs / SonarQube | `cargo clippy`（官方，规则细致） |
| 文档 | Javadoc | `cargo doc` + rustdoc（文档测试会真实编译） |
| 测试 | JUnit / Mockito | 内置 `#[test]` / `cargo test`，无第三方即可 TDD |
| IDE | IntelliJ IDEA / Eclipse | rust-analyzer + RustRover / VS Code |

Rust 的突出优势是**工具链高度统一**：`cargo fmt`/`clippy`/`doc`/`test` 都是官方标配，团队无需争论选哪个格式化器；文档示例是"可执行测试"，不会出现"文档代码早已过时"的问题。

### 8.2 生态与适用场景

- **Java 生态**： Spring 全家桶、Hibernate、Kafka、Flink、Hadoop、Android SDK——企业后端与大数据的事实标准；人才储备巨大；遗留系统与框架集成无出其右；
- **Rust 生态**： WebAssembly、浏览器引擎（Firefox/Servo）、云基础设施（Docker 部分组件、AWS Firecracker）、数据库（TiKV、DataFusion）、系统工具（ripgrep、fd）、嵌入式与机器人（ROS 2）；正在向 Web 后端（Axum、Actix）扩张，但企业级中间件生态仍小于 Java。

### 8.3 学习曲线

- Java：语法直观，GC 让开发者少操心内存，入门快；但要真正掌握 JVM 调优、并发包、 Spring 生态，同样需要多年积累；
- Rust：语法本身不难，难在**所有权/借用/生命周期**这套新心智模型——前 1–2 周会频繁与借用检查器搏斗；一旦跨过，会内化成"编译期就能推理资源"的能力。

---

## 九、优劣总结与选型建议

| 场景 | 推荐 | 理由 |
|------|------|------|
| 大型企业后端、已有 Spring 体系 | Java | 生态、人才、中间件集成成熟 |
| Android 应用 | Java/Kotlin | 官方支持 |
| 大数据管线（Flink/Spark/Hadoop） | Java/Scala | 生态绑定 |
| 高性能网络服务、边缘计算、Serverless | Rust | 冷启动快、内存低、延迟稳定 |
| 操作系统/驱动/嵌入式/WASM | Rust | 无 GC、无运行时、内存安全 |
| 命令行工具 | Rust | 单文件分发、启动快 |
| 快速原型/脚本式开发 | Java（或 Python） | 迭代快，Rust 早期摩擦大 |
| 对内存安全有强要求又不想放弃性能 | Rust | 编译期安全，无 GC 开销 |

**选择 Rust 的核心理由**：可预测的延迟与内存、编译期消除整类 bug、无需 GC 的大型系统。
**选择 Java 的核心理由**：生态规模、开发效率、人才与遗留系统、成熟的托管运行时。

两者并非对立：很多系统是 Java 主体 + Rust 性能关键模块（JNI/FFI 桥接），或 Rust 基础设施 + Java 业务层。

---

## 十、Java 开发者的思维转换清单

![Java 到 Rust 的概念映射](pic/java-to-rust-mapping.svg)

| Java 概念/习惯 | Rust 对应 | 关键差异 |
|---------------|-----------|----------|
| `null` | `Option<T>` | 必须显式处理 `None`；编译器强制 |
| checked exception | `Result<T, E>` + `?` | 失败是返回值，不是跳栈；`From` 做类型转换 |
| unchecked exception / bug | `panic!` | 不可恢复；库里应避免 |
| `try/finally` 清理 | `Drop` / RAII | 作用域结束自动析构，不用写 finally |
| `class` + 继承 | `struct` + `impl` + trait + 组合 | 无继承；行为复用靠 trait |
| `interface` | `trait` | 有默认方法、泛型 trait、孤儿规则 |
| `List<T>` / `Map<K,V>` | `Vec<T>` / `HashMap<K,V>` | 无装箱；泛型单态化 |
| `Integer`（装箱） | `i32`（裸值） | 无装箱开销 |
| `String` 可变 | `String` 可改 + `&str` 借用 | 明确的拥有/借用区分 |
| `synchronized` / 锁 | `Mutex` + `Arc` + `Send`/`Sync` | 编译期检查线程安全 |
| `==` 比较引用 | `==` 比较值；`PartialEq` trait | 语义不同 |
| `var` | `let`（全推断） | Rust 推断更强 |
| `final` | 默认不可变；`mut` 显式可变 | 默认相反 |
| `Optional` | `Option` | Rust 版本是语言核心，享受 NPO 零开销 |
| Maven/Gradle | Cargo | 单文件、内置 test/fmt/clippy/doc |
| Spring DI | 无直接对应 | 通常用泛型、trait object、显式构造 |

### 10.1 三条最重要的"肌肉记忆"改写

1. **看到"可能没有"就写 `Option<T>`**，不要想着"返回 null 吧"；
2. **看到"可能失败"就写 `Result<T, E>`**，不要想着"抛异常吧"；只在真正的 bug 上用 `panic!`；
3. **看到"共享状态"就想"能不能转移所有权 / 用消息传递"**，再考虑 `Arc<Mutex<T>>`。

### 10.2 配套学习工程

本对比文档配套的可运行学习工程在 `D:\code\workspace\rust-relearn`：

- `src/trpl/`：TRPL 中文版第 2–20 章对照代码（第 4 章所有权、第 9 章错误、第 13 章迭代器等）；
- `src/nomicon/`：Rustonomicon 01–09 专题（ unsafe、布局、生命周期、MiniVec 等）；
- `src/modern/`：Rust 2024 Edition 与 1.85–1.100 新特性；
- 运行：`cargo run --bin tour -- 04`、`cargo run --bin tour -- nomicon 01`。

---

## 附：图表清单

| 图片 | 内容 |
|------|------|
| `pic/rust-java-philosophy.svg` | 设计哲学与运行模型总览 |
| `pic/java-null-vs-rust-option.svg` | NULL 场景处理流程对比 |
| `pic/java-exception-vs-rust-result.svg` | 异常与 Result 错误模型对比 |
| `pic/java-gc-vs-rust-ownership.svg` | GC 与所有权/借用对比 |
| `pic/java-vs-rust-concurrency.svg` | 并发模型对比 |
| `pic/java-to-rust-mapping.svg` | Java → Rust 概念映射 |

> 所有配图均为自包含 SVG（白色底卡片 + 显式颜色），在明暗主题下均可阅读。
