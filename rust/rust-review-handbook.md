# Rust 复习手册（2026-12 版）

给系统学过《Rust 程序设计语言》（TRPL）和 Rustonomicon、但一段时间没写而手生的人：用 10 分钟捡回核心心智模型，再用一小时对齐 Rust 2024 Edition 与 1.85 → 1.100 的变化。核验日期：2026-12-19；当时最新稳定版：Rust 1.100.1（2026-11-27）；下一个计划发布：1.101.0（2026-12-24，仍处于 beta）。

<!-- group: 开始 -->
## 00 · 10 分钟速览 {#quick}

<p class="section-lead">如果今天只有 10 分钟，只读这一节。每条都写成“结论 + 最常见的误解”，后面各章再展开。</p>

<div class="card-grid">
<div class="mini-card"><div class="mini-num">01</div><h3>所有权</h3><p>每个值同时只有一个所有者；赋值、传参默认是<strong>移动</strong>；只有 <code>Copy</code> 类型才隐式复制。移动后原变量失效，<code>clone()</code> 是显式复制，不是消错按钮。</p></div>
<div class="mini-card"><div class="mini-num">02</div><h3>借用</h3><p><code>&amp;T</code> 可同时多个、只读；<code>&amp;mut T</code> 只能一个、可写；两者不能重叠使用。安全 Rust 中通过 <code>&amp;T</code> 改值的唯一底层例外是 <code>UnsafeCell</code>。</p></div>
<div class="mini-card"><div class="mini-num">03</div><h3>生命周期</h3><p>引用不能比数据源活得更久；NLL 让借用到最后一次使用为止。<code>T: 'static</code> 表示“不含非静态借用”，<code>String</code> 也满足。E0597/E0716 先找临时值。</p></div>
<div class="mini-card"><div class="mini-num">04</div><h3>Trait 多态</h3><p>泛型与 <code>impl Trait</code> 参数是静态分发（单态化）；<code>dyn Trait</code> 是 vtable 动态分发，要求 dyn 兼容。返回位置的 <code>impl Trait</code> 是具体但不透明类型，调用方不能命名它。</p></div>
<div class="mini-card"><div class="mini-num">05</div><h3>错误处理</h3><p>可恢复错误用 <code>Result</code> + <code>?</code>；库暴露具体错误类型，应用层补充上下文。<code>panic!</code> 只用于 bug 或不变量被破坏，不用于普通输入、IO 或网络错误。</p></div>
<div class="mini-card"><div class="mini-num">06</div><h3>共享可变</h3><p>单线程用 <code>Rc&lt;RefCell&lt;T&gt;&gt;</code>，多线程用 <code>Arc&lt;Mutex&lt;T&gt;&gt;</code> 或 <code>Arc&lt;RwLock&lt;T&gt;&gt;</code>。不要跨 <code>.await</code> 持有锁或 <code>RefCell</code> 借用；<code>RefCell</code> 与锁都不会延长 guard 的生命。</p></div>
<div class="mini-card"><div class="mini-num">07</div><h3>Send / Sync</h3><p><code>Send</code>：所有权可转移到别的线程；<code>Sync</code>：<code>&amp;T</code> 可被多个线程共享。<code>Rc</code>、<code>RefCell</code> 都不是；<code>MutexGuard</code> 通常不是 <code>Send</code>。手写 <code>unsafe impl</code> 是在承诺不变量。</p></div>
<div class="mini-card"><div class="mini-num">08</div><h3>async</h3><p><code>async fn</code> 返回惰性 <code>Future</code>，被 executor 轮询才推进；<code>spawn</code> 要求 <code>Send + 'static</code>；<code>select!</code> 会丢弃输掉的 future，要检查取消安全；阻塞或重 CPU 放 <code>spawn_blocking</code> 或专用线程。</p></div>
<div class="mini-card"><div class="mini-num">09</div><h3>unsafe</h3><p><code>unsafe</code> 只解锁五类操作：解引用裸指针、调用 unsafe 函数、访问可变静态量、实现 unsafe trait、访问 union 字段。它不关闭借用检查；soundness 靠你守住有效值、对齐、初始化、别名、provenance 与析构约定。</p></div>
<div class="mini-card"><div class="mini-num">10</div><h3>Drop 与临时值</h3><p>局部变量按声明逆序析构，结构体字段按声明顺序析构；<code>let _ = x</code> 立即丢弃，<code>let _x = x</code> 绑定到作用域末尾。需要时可把所有权“换出来”：<code>mem::take</code>、<code>mem::replace</code>、<code>Option::take</code>。</p></div>
<div class="mini-card"><div class="mini-num">11</div><h3>Cargo 与工程</h3><p><code>check</code> / <code>clippy</code> / <code>fmt</code> / <code>test</code> / <code>doc</code> / <code>tree -e features</code> 是基本功。feature 必须是加性的且会合并；edition 按 crate 独立选择；<code>rust-version</code> 声明 MSRV；CI 用 <code>--locked</code>。</p></div>
<div class="mini-card"><div class="mini-num">12</div><h3>2024 与最新版</h3><p>2024 Edition 自 1.85 稳定。最容易撞的四项：<code>if let</code>/尾表达式临时作用域、RPIT 捕获所有生命周期、<code>unsafe extern</code> 与 unsafe 属性、禁止引用 <code>static mut</code>。1.100 稳定了 <code>!</code>、Allocator、DropGuard，并把旧 edition 的 never type fallback 也改成 <code>!</code>。</p></div>
</div>

:::callout note 怎么用这本手册
- **只有 10 分钟**：读本节 → 看 §10 的 2024 变化表 → 扫一眼 §11 的版本时间线。
- **有 45 分钟**：§00 → §01 到 §08，每节的标题、表格、代码和 `坑` 提示优先 → §10。
- **有一小时且准备写代码**：加读 §09、§12 错误速查、§13 审查清单，最后做 §14 自测题（先答再展开）。
- **只关心新版本**：直接看 §10、§11；其中带 `1.94+`、`1.100+` 标签的示例需要对应版本的工具链，写代码前先用 `rustc --version` 确认。
:::

<!-- group: 语言核心 -->
## 01 · 所有权、借用与生命周期 {#ownership}

<span class="version-tag">基础 · 2024 有临时作用域变化</span>

### 1.1 移动、复制与 Drop

- **移动是默认值**。`let b = a;` 之后 `a` 不可再用；函数传参、返回、放进集合同理。移动只是位拷贝加“旧变量失效”的编译期约束。
- **`Copy` 是隐式复制的标记 trait**：要求所有字段都 `Copy`，且类型不能实现 `Drop`。常见：整数、浮点、`bool`、`char`、`&T`、共享引用、由它们组成的数组/元组；`String`、`Vec<T>`、`Box<T>` 不是 `Copy`。
- **`Clone` 是显式深/浅复制**，可能分配内存。`clone()` 合法，但先问：是真需要第二份所有权，还是只想借用/重排流程/用索引？
- **`Drop::drop` 不能手动调用**；作用域结束自动运行，或 `drop(x)`、`ptr::drop_in_place`、`mem::drop`。`Drop` 里 panic 时若正在展开另一个 panic，进程会直接 abort。

```rust
let s1 = String::from("hello");
let s2 = s1;            // 移动：s1 失效
// println!("{s1}");     // E0382: borrow of moved value

let x = 5;
let y = x;              // i32: Copy，x 仍可用
let z = x + y;

#[derive(Clone, Debug)]
struct Config { name: String }
let c2 = Config { name: "dev".into() };
let c3 = c2.clone();    // 显式复制；String 会分配
```

### 1.2 借用规则与 NLL

同一时刻，对同一份数据只能处于以下之一：

1. 任意多个共享借用 `&T`（只读）；
2. 恰好一个可变借用 `&mut T`（独占读写）；
3. 没有借用，直接由所有者使用或移动。

借用检查器（NLL，非词法生命周期）按“最后一次使用”结束借用，而不是按花括号结束；因此把可变借用的使用挪到后面，常常就能编译。

```rust
let mut v = vec![1, 2, 3];
let first = &v[0];
println!("{first}");    // first 最后一次使用：不可变借用在此结束
v.push(4);              // OK
```

:::callout tip 借用报错时的优先修复顺序
1. **缩小借用范围**：把 `&x`、`x.borrow_mut()`、`lock()` 的 guard 放进更小的块；不要跨 `await` 或循环迭代持有。
2. **拆开字段或结构**：同时可变借用两个不同字段是允许的；切片用 `split_at_mut`、`chunks_mut` 或 `get_disjoint_mut`（1.86+）。
3. **交出/换出所有权**：`mem::take`、`mem::replace`、`Option::take`、`std::mem::swap`；集合元素需要“先取出、处理、再放回”。
4. **索引代替引用**：先记录下标，释放借用后再访问。
5. **最后才考虑** `Rc<RefCell<T>>` / `Arc<Mutex<T>>`：它们把编译期检查换成运行时失败或锁开销，不是通用橡皮擦。
:::

### 1.3 生命周期：关系，不是“活多久”

生命周期参数描述“引用必须有效的作用域关系”，不会让对象活得更久。省略规则只适用于函数/方法签名（不适用于结构体、`impl` 块、类型别名）：

1. 每个输入引用各自得到一个不同的匿名生命周期参数；
2. 如果只有一个输入生命周期，输出引用使用它；
3. 如果有 `&self` 或 `&mut self`，输出引用使用 `self` 的生命周期。

```rust
fn longest<'a>(x: &'a str, y: &'a str) -> &'a str {
    if x.len() >= y.len() { x } else { y }
}

fn first_word(s: &str) -> &str {           // 编译器补成 fn first_word<'a>(s: &'a str) -> &'a str
    s.split_whitespace().next().unwrap_or("")
}

impl Config {
    fn name(&self) -> &str { &self.name }  // 输出生命周期来自 &self
}
```

- **`&'static T`**：指向程序整个运行期都有效的数据（字符串字面量、`Box::leak` 的返回值等）。
- **`T: 'static`**：表示 `T` 不包含任何非 `'static` 的借用；`String`、`Vec<i32>`、`i32` 都满足，并不要求 `T` 本身是静态内存。`Box<dyn Trait>` 默认就是 `Box<dyn Trait + 'static>`。
- **高阶生命周期（HRTB）**：`for<'a> Fn(&'a str) -> &'a str`；`for<'a>` 常可省略为 `Fn(&str) -> &str`。闭包和 `Fn` 返回引用时想不清生命周期，多半需要 HRTB 或 `AsyncFn`（异步闭包见 §06）。
- **结构体持有引用**必须显式写生命周期参数；如果你不想管理，就先考虑直接拥有数据（`String`、`Vec<T>`、`Arc<str>`）。
- **返回引用报错**（E0515/E0597）：不能返回指向局部变量的引用。要么返回拥有所有权的值，要么返回索引/区间，要么把数据交给调用者。

### 1.4 临时值：E0716/E0597 的常客

函数调用、`?`、`format!`、`String::from` 等产生的值会落入临时值作用域。两个高频坑：

```rust
fn make() -> String { String::from("hi") }

let s = make().as_str();          // E0716: temporary value dropped while borrowed
let owned = make();
let s2 = owned.as_str();          // OK：数据源绑定到了局部变量

let n = make().len();             // OK：只需要临时值的长度，不保留引用
```

```rust
use std::sync::Mutex;
let m = Mutex::new(0);
m.lock().unwrap().clone();        // guard 在语句末释放
// let g = m.lock().unwrap();      // 若需要长期持有，显式绑定，并注意作用域
```

`let _ = expr;` 会立刻丢弃值；`let _guard = expr;` 则绑定到作用域末尾，这是 RAII guard 能生效的原因。**2024 Edition 收紧了 `if let` 与尾表达式的临时作用域**，原先能编译的代码可能报 E0597/E0716；迁移方式见 §10。

:::callout warn 2024 之前写惯了的临时值技巧
- `let x = { &String::from("1234") }.len();` 在 2021 能编译，2024 会失败：临时 `String` 在块结束时就被丢弃。把块结果先绑定成局部变量，或直接 `let x = "1234".len();`。
- 尾表达式返回借用临时值的结构时，2024 先丢弃临时值、再丢弃局部变量。用 `cargo fix --edition` 能定位大多问题，但不会替你决定语义，见 §10。
:::

## 02 · Trait、泛型与多态 {#traits}

<span class="version-tag">基础 · 1.86 trait upcasting · 1.100 稳定 !</span>

### 2.1 五种“多态写法”怎么选

| 写法 | 分发方式 | 类型可命名性 | 常见用途与限制 |
| --- | --- | --- | --- |
| 泛型参数 `T: Trait` | 静态（单态化） | 调用方指定具体类型 | 库内热路径、零成本抽象；二进制膨胀、编译变慢 |
| 参数位置 `impl Trait` | 静态（匿名泛型） | 调用方不能 turbofish 指定 | 简化函数签名；每个参数是独立匿名类型 |
| 返回位置 `impl Trait` | 静态（不透明具体类型） | 调用方不能命名，只能通过 trait 使用 | 隐藏实现、返回迭代器/闭包/future；2024 捕获规则见 §10 |
| `&dyn Trait` / `Box<dyn Trait>` | 动态（vtable） | 具体类型被擦除 | 异构集合、插件/回调、减小单态化；有间接调用成本，要求 dyn 兼容 |
| `enum` 分派 | 静态（标签联合） | 可命名 | 变体固定且可枚举时最地道；类型安全、无堆分配 |

- **`impl Trait` 返回不是“随便某个实现了 Trait 的类型”**，而是编译器选定的一个具体类型；函数内部所有 `return` 分支必须是同一个类型。需要返回不同分支时用 `Box<dyn Trait>` 或枚举。
- **dyn 兼容（旧称 object safety）**：trait 不能有返回 `Self` 的方法（除非 `where Self: Sized`）、泛型方法、关联常量；有关联类型时必须写出来，例如 `Box<dyn Iterator<Item = u8>>`。`clone` 这种要求 `Self: Sized` 的方法可以放在 `where Self: Sized` 里，从而不破坏 dyn 兼容。
- **孤儿规则**：不能为外部类型实现外部 trait；在 `impl<P1..Pn> ForeignTrait<T1..Tn> for T0` 中，至少要有一个类型（包括 `T0`）是本地类型，且它之前不能出现未被本地类型覆盖的泛型参数。最常见的合法做法是 newtype：`struct Wrapper(Vec<u8>);` 然后为 `Wrapper` 实现外部 trait。`&T`、`&mut T`、`Box<T>`、`Pin<P>` 是 fundamental，会穿透看内部类型。
- **关联类型 vs 泛型参数**：`Iterator<Item = u8>` 一个类型只能有一种 `Item`；`From<T>` 是泛型参数，同一个类型可以实现多个 `From<A>`、`From<B>`。需要“同一类型多种实现”时用泛型参数，需要更好类型推断和约束时用关联类型。

### 2.2 相干性、blanket impl 与 trait 上溯

- `impl<T: Display> MyTrait for T` 一旦存在，就不能再为任何实现了 `Display` 的本地类型单独实现 `MyTrait`——重叠实现（E0119）是硬错误，specialization 仍未稳定。设计库时谨慎使用 blanket impl。
- **Trait object upcasting（1.86+）**：可以把 `&dyn Sub` / `Box<dyn Sub>` 向上转成 `&dyn Super` / `Box<dyn Super>`，前提是 `trait Sub: Super`。结合 `Any` 时可以直接拿回 `&dyn Any` 做向下转型，不必再手写 `as_any` 方法。

```rust
trait Animal { fn name(&self) -> &str; }
trait Pet: Animal {}

struct Dog;
impl Animal for Dog { fn name(&self) -> &str { "dog" } }
impl Pet for Dog {}

let pet: &dyn Pet = &Dog;
let animal: &dyn Animal = pet;   // Rust 1.86+：trait upcasting
assert_eq!(animal.name(), "dog");
```

### 2.3 `impl Trait` 返回值、RPITIT 与 async trait

- RPIT 的隐藏类型在函数体内固定；调用方只能使用声明的 trait bound。1.82 起可用精确捕获 `+ use<'a, T>`；**2024 Edition 默认捕获作用域内所有生命周期**（含未出现在签名中的输入生命周期），这会影响调用方的借用长度，详见 §10。
- **trait 中的 RPITIT 与 `async fn` 自 1.75 稳定**；1.87 起 RPITIT 也支持 `use<..>` 精确捕获。注意：`async fn` 在 trait 中返回的 future 默认不保证 `Send`，写泛型代码或 `tokio::spawn` 时常常需要 `-> impl Future<Output = T> + Send`，或使用 `trait-variant` crate 生成 `Send` 版本。trait 中的 `async fn` 也不是 dyn 兼容的；需要 `dyn` 时用 `async-trait` crate（装箱 future）或把接口改成返回 `Pin<Box<dyn Future + Send + '_>>`。
- **GAT（泛型关联类型，1.65 稳定）**用于 lending iterator、`Fn` 家族等需要关联类型带生命周期的场景：

```rust
trait LendingIterator {
    type Item<'a> where Self: 'a;
    fn next(&mut self) -> Option<Self::Item<'_>>;
}
```

- **never type `!`（1.100 稳定）**：没有值的类型，表示发散计算（`return`、`break`、`panic!`、`std::process::exit`）。`!` 可以强制转换为任何类型；因此 `Result<T, !>` 只可能是 `Ok`，`match` 的某个分支 `return` 也能和另一分支统一类型。`std::convert::Infallible` 现在就是 `!` 的别名，所有旧 API 继续可用。

```rust
// 1.100+：! 可以用在任意类型位置
fn always_ok() -> Result<u32, !> { Ok(42) }

fn caller() -> Result<(), String> {
    let n = always_ok()?;        // 错误分支是 !，可强转为 String
    println!("{n}");
    Ok(())
}
```

:::callout warn 1.100 的 never type fallback 变化
1.100 不只稳定了 `!`，还把**所有 edition** 的 never type fallback 从 `()` 改成了 `!`（2024 早在 1.85 就这样）。极少数依赖“默认推断为 `()`”的泛型代码会突然报错，典型是忽略了一个泛型返回值、或 `?` 的残余类型没人约束。遇到时加显式类型标注/turbofish；先 `cargo update` 依赖，很多生态 crate 已修复。1.92 起相关 future-compat lint 已默认拒绝，遇到报错不要直接 `allow` 掉。
:::

## 03 · 错误处理与 panic 边界 {#errors}

<span class="version-tag">基础 · 1.89 Result::flatten · 1.92 无错误类型不再触发 must_use</span>

### 3.1 库与应用的分工

- **库**：返回具体、可匹配的错误枚举（实现 `std::error::Error + Display + Debug`，并保留 `source()` 链）。调用方要按错误类型分支，所以不要在公开 API 里返回 `anyhow::Error` 或 `Box<dyn Error>`。
- **应用 / 二进制**：在 `main` 或任务边界把错误聚合成人可读信息（`anyhow`、`eyre` 等），打印链路与上下文，返回退出码。
- **`?` 的机制**：对 `Result<T, E>` 使用 `?` 会把 `E` 通过 `From` 转成当前函数的错误类型，并提前返回。等价于心写的 `match`，不是异常。`Option` 也能用 `?`，但只在返回 `Option` 的函数里。
- **`panic!`**：用于程序 bug、不变量被破坏、不可能发生的情况。用户输入错误、文件不存在、网络超时、JSON 字段缺失，都是可恢复错误，不应 panic。`catch_unwind` 只适合 FFI 边界、线程池隔离、测试等场景；`panic = "abort"` 时无法捕获，且 panic 跨越 `extern "C"` 边界是 UB（Rust 1.81 起在边界直接 abort）。
- **测试/原型/不变量已证明**时 `unwrap` / `expect` 可以接受；生产路径上的 `expect` 应写明被违反的不变量，例如 `.expect("invariant: len checked above")`。

```rust
// Cargo.toml: thiserror = "2"
use thiserror::Error;

#[derive(Debug, Error)]
pub enum LoadError {
    #[error("读取配置失败")]
    Io(#[from] std::io::Error),
    #[error("第 {line} 行不是整数")]
    Parse { line: usize, #[source] source: std::num::ParseIntError },
}
```

```rust
use std::process::ExitCode;

fn main() -> ExitCode {
    match run() {
        Ok(()) => ExitCode::SUCCESS,
        Err(err) => {
            eprintln!("error: {err}");   // anyhow 可用 {err:#} 打印完整 source 链
            ExitCode::FAILURE
        }
    }
}
```

### 3.2 Option / Result 常用组合子

| 需求 | 写法 |
| --- | --- |
| 把 `None` 变成错误 | `opt.ok_or_else(|| MyError::Missing)?` |
| 有值时转换，没有时给默认值 | `opt.map_or(default, f)`、`opt.map_or_else(g, f)` |
| 可失败的链式转换 | `opt.and_then(|x| parse(x).ok())`、`res.and_then(|x| next(x))` |
| 交换 `Option<Result<T, E>>` 与 `Result<Option<T>, E>` | `.transpose()` |
| 展平嵌套结果 | `res.flatten()`（1.89+）、`opt.flatten()` |
| 早退且避免右金字塔 | `let Some(x) = opt else { return Err(...); };` |
| 对错误类型做映射 | `.map_err(MyError::from)`、`.inspect_err(|e| tracing::warn!(?e))` |
| 忽略成功值、保留 `?` | `foo()?;`；若错误类型不可构造（`!`/`Infallible`），1.92 起不会触发 `unused_must_use` |

```rust
fn parse_port(s: &str) -> Result<u16, String> {
    let port: u16 = s.trim().parse().map_err(|e| format!("端口无效: {e}"))?;
    if port == 0 {
        return Err("端口不能为 0".into());
    }
    Ok(port)
}

fn first_even(nums: &[i32]) -> Option<i32> {
    nums.iter().copied().find(|n| n % 2 == 0)
}
```

:::callout tip 健壮性边界
- 解析外部输入时用 `TryFrom`、`str::parse`、`serde` 校验，而不是“先信任再检查”。类型上把已校验的值包成 newtype（`struct Port(u16)`，构造函数校验 1..=65535），即 **parse, don't validate**。
- `#[must_use]` 标在纯函数或必须处理的结果上；`Result` 本身已是 `must_use`。`let _ = res;` 会显式吞掉错误，慎用。
- `main` 返回 `Result<(), E>` 也可以，但自定义 `ExitCode` 更可控；CLI 约定：正常结果写 stdout，诊断写 stderr，失败给非零退出码。
:::

## 04 · 集合、迭代器、字符串与数字 {#std}

<span class="version-tag">基础 · 1.86 get_disjoint_mut · 1.91 strict 运算 · 1.94 array_windows · 1.98 format_into</span>

### 4.1 迭代器：惰性、所有权与收集

- `iter()` 产生 `&T`，`iter_mut()` 产生 `&mut T`，`into_iter()` 消耗容器产生 `T`。`for x in v` 等价于 `v.into_iter()`；`for x in &v` 是 `(&v).into_iter()`。
- 适配器是惰性的，只有 `collect`、`fold`、`for_each`、`sum` 等消费者才驱动。`map`、`filter` 不会分配中间集合。
- `collect::<Result<Vec<_>, _>>()` 在遇到第一个 `Err` 时短路——比循环里手动 `?` 更简洁。
- **2024 Edition 的 `Box<[T]>`**：`into_iter()` 现在消耗 box 并产出 `T`；2021 中方法调用会自动借用、产出 `&T`，迁移时注意（§10）。
- 切片/集合的实用新 API：`get_disjoint_mut`（1.86，一次拿多个不相交可变引用，见下）、`HashMap::extract_if`/`HashSet::extract_if`（1.88）、`BTreeMap/BTreeSet::extract_if`（1.91）、`array_windows`（1.94，定长窗口，元素是 `&[T; N]`）、`Vec::push_mut`/`insert_mut`（1.95，返回 `&mut T`）、`Vec::from_parts`/`into_parts`（1.99）。

```rust
let v = &mut [1, 2, 3];
let [a, b] = v.get_disjoint_mut([0, 2]).unwrap();
*a = 10;
*b = 30;
assert_eq!(v, &[10, 2, 30]);

let nums: Result<Vec<i32>, _> = ["1", "2", "x"]
    .iter()
    .map(|s| s.parse::<i32>())
    .collect();
assert!(nums.is_err());          // 遇到 "x" 就短路返回 Err

use std::collections::HashMap;
let mut counts = HashMap::new();
for word in "a b a".split_whitespace() {
    *counts.entry(word).or_insert(0) += 1;
}
assert_eq!(counts["a"], 2);
```

```rust
// 1.94+：常量长度窗口；闭包参数模式会让长度 N 自动推断为 4
fn has_abba(s: &str) -> bool {
    s.as_bytes()
        .array_windows()
        .any(|[a1, b1, b2, a2]| (a1 != b1) && (a1 == a2) && (b1 == b2))
}
```

### 4.2 字符串：索引是字节，不是字符

- `str` 是 UTF-8 字节序列；`len()` 是字节数，`chars().count()` 才是标量值个数（仍不是用户感知的“字”）。`s[range]` 在端点不是字符边界时直接 panic；用 `s.get(range)` 得到 `Option<&str>`，或 `split_at_checked`、`floor_char_boundary`/`ceil_char_boundary`（1.91）。
- 字符串是字节切片，不能按 `s[0]` 取字符；遍历用 `chars()`、`char_indices()`；需要字素簇用 `unicode-segmentation` crate。
- 常用构造：`String::from_utf8(vec)` 校验 UTF-8；`String::from_utf8_lossy(&bytes)`；1.98 起有 `String::from_utf16le/from_utf16be` 及 `from_utf16_lossy` 对应版本、`String::from_utf8_lossy_owned`（1.99）。
- `str::substr_range`（1.98）：**反查一个已经借自父串的子串在父串中的字节区间**，不是 `find`。它按地址包含关系工作，所以另起一份内容相同的 `String` 会返回 `None`，同一文本的重复出现也不会混淆。适合给解析器返回的 `&str` token 还原源码位置。

```rust
let s = "你好, Rust";
assert_eq!(s.len(), 12);                 // 字节数
assert_eq!(s.chars().count(), 8);        // 标量值数
assert_eq!(s.find("Rust"), Some(8));     // 字节下标
assert_eq!(s.get(0..6), Some("你好"));   // 0..6 是合法字符边界
assert_eq!(s.get(0..1), None);           // 1 不是字符边界

let doc = String::from("alpha beta");
let word = &doc[6..10];
let range = doc.substr_range(word).unwrap(); // 1.98+；不搜索文本，只还原来源
assert_eq!((range.start, range.end), (6, 10));
```

- 文件路径用 `Path`/`PathBuf`/`OsStr`，不要假设一定是 UTF-8；`to_string_lossy()` 只用于展示。命令行参数用 `env::args_os()` 更稳，`clap` 也支持非 UTF-8 处理。
- **CLI 小工具注意 BrokenPipe**：Rust 默认忽略 `SIGPIPE`，`println!` 在管道关闭时会 panic。对 `| head` 友好的写法是 `writeln!(io::stdout().lock(), ...)` 并显式把 `ErrorKind::BrokenPipe` 当作正常退出；或使用 `std::io::stdout().lock()` 缓冲写入。
- `write!`/`println!` 支持捕获变量：`println!("{name}: {count}")`；调试用 `{:#?}` 多行展开；十六进制 `{:#x}`、二进制 `{:#b}`；`format!` 会分配，热路径可复用 `String` + `write!`。

### 4.3 数字：溢出、转换与格式化

- 整数溢出：debug 构建与 `overflow-checks = true` 时 panic；release 默认回绕（`overflow-checks = false`）。**不要依赖 release 的回绕语义表达业务**，显式选择 `checked_*` / `wrapping_*` / `saturating_*` / `overflowing_*`。
- 1.91 起有 `strict_add/sub/mul/div/rem/neg/shl/shr/pow` 等：**任何溢出都无条件 panic**，不随 profile 变化，适合“这里绝不允许溢出”的确定性断言。需要类型级语义可用 `Wrapping<T>`、`Saturating<T>`。
- `as` 转换：整数间截断/符号扩展；浮点转整数是饱和并截断小数（NaN 变 0）；整数转浮点可能丢精度。涉及范围保证时用 `TryFrom`/`try_into`，而不是 `as`。
- 浮点：`NaN != NaN`，不能直接 `==`；比较用 `total_cmp`（全序）或 `partial_cmp`；哈希/排序敏感场景可用 `ordered-float`。1.98 的 `algebraic_add/sub/mul/div/rem` 允许编译器按实数代数重排（类似 `-ffast-math`，结果不确定但**不会 UB**），只用于数值计算可接受误差的场景，不要用于位精确、财务或可复现实验。
- 整数格式化：1.98 起 `format_into(&mut NumBuffer)` 直接写入栈上缓冲区并返回 `&str`，避免 `fmt` 动态分发，性能接近 `itoa`，普通格式化需求可不再引 `itoa`。

```rust
use core::fmt::NumBuffer;

let mut buf = NumBuffer::new();
let s = 1972u32.format_into(&mut buf);   // 1.98+
assert_eq!(s, "1972");

assert_eq!(u8::MAX.checked_add(1), None);
assert_eq!(u8::MAX.wrapping_add(1), 0);
assert_eq!(u8::MAX.saturating_add(1), 255);
// let _ = u8::MAX.strict_add(1);        // 1.91+：release 下也 panic
```

:::callout tip 排序与比较
- 排序结构体：`sort_by_key` 会为每个元素调用 key 函数；key 计算昂贵时用 `sort_by_cached_key`。自定义 `Ord` 必须与 `PartialEq` 一致，`Ord` 必须是全序。
- `sort` 是稳定排序，`sort_unstable` 更省内存/更快但不保证相等元素顺序。浮点排序用 `sort_by(|a, b| a.total_cmp(b))`。
- 哈希集合的迭代顺序不确定；要确定性输出，先 `sort` 或在诊断中保留排序。`HashMap` 默认用随机种子防哈希洪水，性能敏感时可换 `FxHashMap`，但不要用于不可信输入。
:::

<!-- group: 并发、工程与 unsafe -->
## 05 · 智能指针、内部可变性与并发 {#concurrency}

<span class="version-tag">基础 · 1.86 get_disjoint_mut · 1.92 RwLock 降级 · 1.95 Atomic update</span>

### 5.1 选型表：先问“谁拥有、谁修改、跨不跨线程”

| 类型 | 所有权与共享 | 线程性 | 可变性检查 | 典型用途与代价 |
| --- | --- | --- | --- | --- |
| `Box<T>` | 唯一所有 | 随 `T` | 编译期借用 | 堆分配、递归类型、dyn Trait、DST；零运行时借用成本 |
| `Rc<T>` | 多所有者、非原子计数 | `!Send + !Sync` | 共享部分只读 | 单线程图/共享只读；`Weak` 破环；计数非原子 |
| `Arc<T>` | 多所有者、原子计数 | `Send + Sync`（若 `T: Send + Sync`） | 共享部分只读 | 跨线程共享只读；原子计数比 `Rc` 贵；用 `Weak` 破环 |
| `Cell<T>` | `T` 需 `Copy` 多用 | `Send` 若 `T: Send`；`!Sync` | 运行时零借用，直接替换 | 单线程小字段缓存/计数器；`get`、`set`、`replace`、`take` |
| `RefCell<T>` | 单所有者 | `Send` 若 `T: Send`；`!Sync` | 运行时借用计数，冲突会 panic | 单线程“借用检查放到运行时”；guard 不能重叠或跨 await |
| `OnceLock<T>` / `LazyLock<T>` | 全局/局部惰性初始化 | `Send + Sync`（要求满足） | 首次初始化同步 | 静态配置、正则、全局表；初始化失败不可重试（`OnceLock` 需 `get()` 判断） |
| `Mutex<T>` / `RwLock<T>` | 共享可变 | `Send + Sync` 若 `T: Send` | 阻塞锁 + 中毒标记 | 跨线程临界区；锁 guard 是访问入口；`RwLock` 适合读多写少 |
| `Cow<'a, T>` | 借用或拥有 | 随 `T` | 写时 `to_mut` 克隆 | 函数返回“可能借用、偶尔修改”的字符串/切片，减少分配 |

- **`Rc<RefCell<T>>` 是单线程共享可变的组合**，不是默认选择；能用 `&mut` 参数、拆分字段、消息传递、索引解决的，优先不用。
- **`Arc<Mutex<T>>` 是跨线程共享可变的底线组合**。`Arc::make_mut` 需要 `T: Clone`，仅在唯一所有者时原地改，否则克隆内层（写时复制）。`Arc::get_mut` 同理返回 `Option<&mut T>`。
- **`Weak` 不增加强引用计数**：`Rc::downgrade` / `Arc::downgrade` 得到 `Weak`，`upgrade()` 返回 `Option<Rc<T>>`。父子双向引用时，子指向父用 `Weak` 防环；`Rc` 环会泄漏（不是内存安全错误）。
- **`OnceLock` 与 `LazyLock`**：`LazyLock::new(|| ...)` 首次 `Deref` 时初始化；1.94 起有 `get` / `get_mut` / `force_mut`（`force` 早已稳定）。多线程下静态初始化安全。
- **`Cell<T>` / `RefCell<T>` 的 panic 是运行时错误**：`RefCell` 同时出现可变借用会 panic，且 guard（`Ref` / `RefMut`）存活期间借用一直有效。

```rust
use std::cell::RefCell;
use std::rc::Rc;
use std::sync::LazyLock;

let shared = Rc::new(RefCell::new(vec![1, 2]));
let clone = Rc::clone(&shared);
clone.borrow_mut().push(3);
assert_eq!(shared.borrow().len(), 3);

// 坑：条件里的 borrow_mut() 临时 guard 会活过整个 if（包括 then 分支）
// if let Some(v) = shared.borrow_mut().pop() {
//     shared.borrow_mut().push(v); // 运行时 panic: already borrowed
// }
let popped = shared.borrow_mut().pop(); // 语句末 guard 释放
if let Some(v) = popped {
    shared.borrow_mut().push(v);        // OK
}

static CONFIG: LazyLock<Vec<String>> = LazyLock::new(|| {
    vec!["LOG".to_string(), "TRACE".to_string()]
});
assert_eq!(CONFIG.len(), 2);
```

### 5.2 线程、锁与原子操作

- `thread::spawn` 要求 closure 为 `'static + Send`；想借用局部变量用 `thread::scope`（1.63 稳定）或 `rayon`（数据并行）。`JoinHandle::join()` 返回 `Result`：线程 panic 会以 `Err` 传回，不会在 join 处自动展开。
- **锁的要点**：临界区尽量短；**固定加锁顺序**避免死锁；不要把锁 guard 传出去或长期保存；持有锁时不要做 IO/回调/可能 panic 的事。`std::sync::Mutex` 中毒后 `lock().unwrap()` 会 panic；要恢复可用 `lock().unwrap_or_else(|e| e.into_inner())`，或换 `parking_lot::Mutex`（无中毒、更小更快）。
- **原子操作**：`Relaxed` 只保证原子性，不建立跨线程顺序；`Acquire`/`Release` 配对建立 happens-before（release 的写入对 acquire 的读取可见）；`SeqCst` 提供全局顺序，拿不准顺序且性能不敏感时可用。用原子量做“先写数据再置标志”时，数据写放 release、读标志用 acquire；不要用 relaxed 做同步。`AtomicUsize::fetch_add` 等 RMW 操作常见于计数器/自旋锁。
- **通道**：`std::sync::mpsc` 足够做线程间消息；`sync_channel(0)` 是 rendezvous（发送方阻塞到接收方取走），有界通道天然背压。跨线程任务/异步用 `tokio::sync::{mpsc, oneshot, broadcast, watch}`；需要“多消费者”或取消选择用 `crossbeam-channel`。无界通道在生产者快于消费者时会无限涨内存。
- **不要在持锁时调用未知代码/用户回调**：可能反过来获取同一把锁或阻塞很久。`RwLock` 的读/写优先级依平台实现；1.92 起 `RwLockWriteGuard::downgrade` 可把写锁降为读锁。
- **`unsafe impl Send/Sync` 不是消错按钮**：手工实现等于断言“这个类型的所有共享/移动方式都满足内存安全”。常见错误是内部有 `Rc`、`RefCell` 或裸指针却没有同步。

```rust
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, Mutex};

let counter = Arc::new(Mutex::new(0));
let mut handles = Vec::new();
for _ in 0..4 {
    let c = Arc::clone(&counter);
    handles.push(std::thread::spawn(move || {
        for _ in 0..1000 {
            let mut n = c.lock().unwrap(); // 显式短临界区
            *n += 1;
        }
    }));
}
for h in handles { h.join().unwrap(); }
assert_eq!(*counter.lock().unwrap(), 4000);

let data = vec![1, 2, 3];
let sum: i32 = std::thread::scope(|s| {
    let h = s.spawn(|| data.iter().sum::<i32>()); // 借用局部 data，无需 Arc
    h.join().unwrap()
});
assert_eq!(sum, 6);

let hits = AtomicUsize::new(0);          // 仅计数、不需要同步其他数据：Relaxed 足够
hits.fetch_add(1, Ordering::Relaxed);
assert_eq!(hits.load(Ordering::Relaxed), 1);
```

:::callout tip 并发工具速查
- 线程池 / 数据并行：`rayon`（par_iter、scope）；细粒度任务：`rayon::join` 或 `std::thread::scope` 分治；不要为每个小任务 `thread::spawn`。
- 异步共享状态：优先消息传递（`tokio::sync::mpsc`）或由单个任务拥有状态；必须共享时，短同步临界区用 `std::sync::Mutex`（不跨 await），需要跨 await 持有时用 `tokio::sync::Mutex` 或 `RwLock`。
- 无锁不是自动更快：先用锁实现正确版本并测量；原子忙等的 CPU 开销与缓存行竞争常常更糟。`crossbeam` 提供 epoch 回收、并发队列等基础设施。
- 观测：`loom` 穷举/重放并发交错以验证自定义同步原语；`miri` 能发现部分数据竞争与 UB；但都不能替代清晰的不变量。
:::

## 06 · async/await 与 Tokio {#async}

<span class="version-tag">基础 · 1.75 async trait · 1.85 async 闭包 · 1.95 if-let guard</span>

### 6.1 心智模型：Future 是惰性状态机

```rust
pub trait Future {
    type Output;
    fn poll(self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<Self::Output>;
}
```

- `async fn` / `async {}` 不会执行函数体，只构造一个实现 `Future` 的值；必须被 executor `.await` 或 `block_on` 轮询才运行。`.await` 在 `Poll::Pending` 时把控制权交还 executor；唤醒由 `Waker` 负责。标准库只有 `Future` 抽象，没有内置运行时；`tokio` 是主流运行时，`smol`/`embassy` 等按场景选择。
- 组合子：`tokio::join!` / `futures::join!` 并发等待多个 future（同一个任务里交替推进，不是并行）；`try_join!` 遇错提前返回；`tokio::spawn` 创建独立任务，**必须 `.await` JoinHandle 才能拿到结果/感知 panic**（丢弃 JoinHandle 等于 detach）；`JoinSet` 管理一组任务并逐个回收。
- **`spawn` 的约束很实际**：future 必须是 `Send + 'static`；借用局部变量要么在任务内 clone `Arc`/`move` 所有权，要么用 `JoinSet`/`scope` 不跨任务借用。`!Send` 的 future 可在当前线程 runtime 用 `spawn_local`（`LocalSet`）。
- **`Pin` 与 async**：编译器生成的 future 可能自引用（持有跨 `.await` 引用的局部变量），所以轮询接收 `Pin<&mut Self>`。`Box::pin(fut)` 把 future 固定到堆上；`tokio::task::spawn` 已在内部 pin 住它。递归 async fn 必须装箱：`fn f(...) -> Pin<Box<dyn Future<Output = T> + Send + '_>> { Box::pin(async move { ... f(...).await }) }`，或改用循环/`async-recursion` crate。
- **取消安全（cancel safety）**：`select!` 等待多个分支，输掉的 future 被 **drop**；`timeout` 到期也会 drop 超时 future。若一个 future 在 drop 时只完成了部分副作用，复用同一流/状态的下一次调用就可能出错。`tokio::sync::mpsc::Receiver::recv`、`sleep`、`oneshot::Receiver` 等是取消安全的常见例子；`read_exact`、`write_all` 这类可能已推进部分状态的调用要查文档的 Cancel safety 小节，必要时用可恢复的状态机或独立任务。取消安全不等于“事务回滚”：已发生的副作用要自己用幂等键/状态机处理。
- **阻塞与重 CPU 不进 executor**：`std::fs`、`std::net`、CPU 密集计算会卡住 worker。用 `tokio::task::spawn_blocking`（或 rayon）并 `.await` 其结果；不要阻塞 runtime 线程。持 `std::sync::Mutex` 的临界区要短且不能跨 `.await`；`MutexGuard` 不是 `Send`，跨 await 会让 future 不是 `Send`。
- **关闭与背压**：`CancellationToken`（tokio-util）或 `watch` 通道广播关闭信号；所有任务 `select!` 监听；有界 channel 防内存膨胀；`tokio::signal::ctrl_c()` 触发优雅退出并给 drain 设超时。

```rust
use std::time::Duration;

async fn load() -> Result<u32, String> { Ok(42) }

#[tokio::main]
async fn main() {
    match tokio::time::timeout(Duration::from_secs(2), load()).await {
        Ok(Ok(v)) => println!("ok: {v}"),
        Ok(Err(e)) => eprintln!("业务错误: {e}"),
        Err(_elapsed) => eprintln!("超时"),   // 超时后 load() 的 future 被 drop
    }
}
```

```rust
// 典型 !Send：跨 await 持有 std::sync::MutexGuard
use std::sync::Mutex;
let data = Mutex::new(vec![1, 2, 3]);

// tokio::spawn(async move {
//     let mut v = data.lock().unwrap();  // MutexGuard 不是 Send
//     do_io().await;                     // 跨 await 持有 -> future 不是 Send
//     v.push(4);
// });

// 修复 1：在 await 之前结束临界区
let len = {
    let v = data.lock().unwrap();
    v.len()
};
// do_io().await;
// 修复 2：需要跨 await 持有时，换 tokio::sync::Mutex（guard 是 Send）
```

### 6.2 trait 中的 async 与 async 闭包（1.85+）

- **trait 中的 `async fn` / RPITIT（1.75+）**：  
  `trait Repo { async fn get(&self, id: u64) -> Option<String>; }` 可直接写，但不是 dyn 兼容，且返回 future 默认不保证 `Send`。需要 `dyn Repo` 时用 `async-trait`（每个 async 方法装箱成 `Pin<Box<dyn Future + Send + '_>>`）或把方法改成返回 `Pin<Box<dyn Future<Output = T> + Send + '_>>`；需要泛型上下文保证 `Send` 时，用 `trait_variant` crate 的 `#[trait_variant::make(Send)]` 或手写 `-> impl Future<Output = T> + Send`。
- **`async` 闭包（1.85+）**：`async || { ... }` 返回一个 future；与 `|| async { ... }` 不同，它可以借用闭包捕获的变量并让返回的 future 借用参数。配套三个 trait：`AsyncFn`、`AsyncFnMut`、`AsyncFnOnce`（已在 prelude）。写高阶异步函数时用 `F: AsyncFn(&str) -> usize` 比 `for<'a> Fn(&'a str) -> impl Future` 更自然。

```rust
// 1.85+：async 闭包可捕获并借用环境，返回的 future 可借用参数
async fn measure<F>(f: F) -> usize
where
    F: AsyncFn(&str) -> usize,
{
    f("hello").await
}

let prefix = String::from("> ");
let closure = async move |line: &str| prefix.len() + line.len();
let n = measure(closure).await;
assert_eq!(n, 8);   // "> ".len() + "hello".len()
```

```rust
// select! 的取消语义：每轮循环重新创建 future；被丢弃分支的状态不会保留
use tokio::sync::mpsc;
use tokio::time::{sleep, Duration};

async fn wait_or_timeout(mut rx: mpsc::Receiver<u32>) -> Option<u32> {
    tokio::select! {
        msg = rx.recv() => msg,                         // 取消安全
        _ = sleep(Duration::from_secs(1)) => None,     // 超时分支胜出时，recv 被 drop
    }
}
```

:::callout warn async 常见故障定位
- `future cannot be sent between threads safely`：先找跨 `.await` 的 `Rc`、`RefCell` guard、`MutexGuard`、`&T` 非 Sync 引用，或 `Temp` 捕获；用块作用域缩短，或换 `tokio::sync` 锁，或改用 `spawn_local`。
- 任务“没运行”：`async fn` 未 `.await`；`spawn` 未保存/await `JoinHandle`；运行在 `current_thread` 上却阻塞了线程。
- 超时/取消后状态错乱：不满足取消安全；把关键步骤放到独立任务中一次性 `await`，或使用提交-确认协议。
- 吞吐低：runtime worker 被阻塞调用、CPU 计算或大 `Mutex` 临界区占住；用 `spawn_blocking`、`rayon`、channel 批处理；先测量再调 worker 数。
:::

## 07 · Cargo、模块、feature 与测试工具 {#cargo}

<span class="version-tag">工程 · 1.88 自动 GC · 1.97 构建 warning 策略 · 1.100 Cargo lint 与依赖冷却</span>

### 7.1 模块系统与 crate 边界

- `mod foo;` 会在同级目录找 `foo.rs` 或 `foo/mod.rs`；`crate::` 指当前 crate 根，`super::` 父模块，`self::` 当前模块。模块默认私有，`pub` 才对外；`pub(crate)`、`pub(super)`、`pub(in path)` 控制可见范围。
- 对外 API 通过 `pub use` 重导出，让用户不必依赖内部模块路径；库的 `lib.rs` 应把稳定接口集中 re-export。
- 二进制项目也建议有 `lib.rs`（业务逻辑可测）加薄的 `main.rs`（参数解析、调用、退出码）。`#[cfg(test)] mod tests` 是单元测试；`tests/` 是集成测试（每个文件独立 crate，只能测公开 API）；`examples/` 用 `cargo run --example name`。
- **edition 是按 crate 独立选择的**：工作区里可以有 2021 与 2024 成员；依赖的 edition 与你无关。升级工具链不会自动改变 edition。

### 7.2 一份可以直接抄的 Cargo 配置基线

```toml
[package]
name = "tool"
version = "0.1.0"
edition = "2024"
rust-version = "1.85"          # 声明 MSRV；edition 2024 最低需要 1.85

[dependencies]
serde = { version = "1", features = ["derive"] }

[lints.rust]
unsafe_op_in_unsafe_fn = "deny"   # 2024 默认 warn；新项目建议直接 deny

[profile.release]
lto = "thin"                   # 跨 crate 优化；"fat" 更慢但可能更快
codegen-units = 1              # 以编译时间换优化
strip = true                   # 去掉符号；需要回读符号则删掉
panic = "abort"                # 可减小体积、避免 unwind；库 crate 不要设置，由最终二进制决定
```

```toml
# 工作区根 Cargo.toml
[workspace]
members = ["crates/*"]
resolver = "3"                 # edition 2024 默认 resolver 3；根上显式写出更清晰

[workspace.package]
edition = "2024"
rust-version = "1.85"

[workspace.dependencies]
serde = { version = "1", features = ["derive"] }

[workspace.lints.rust]
unsafe_op_in_unsafe_fn = "deny"

[workspace.lints.cargo]
unused_dependencies = "deny"   # 1.100+：Cargo 自带的未使用依赖检查

# 成员 crate：用 workspace 继承
# [package]
# name = "cli"
# version = "0.1.0"
# edition.workspace = true
# rust-version.workspace = true
# [dependencies]
# serde.workspace = true
# [lints]
# workspace = true
```

- **`[lints]` 不会从 `[workspace.lints]` 自动继承**，成员必须写 `[lints] workspace = true`；Cargo 1.100 自带的 `unused_dependencies` 只检查选中的包/构建目标：普通 `cargo check` 会检查 `[dependencies]` 和 `[build-dependencies]`，完全不检查 `[dev-dependencies]`；`cargo check --bin foo` 可能因其他 bin 存在而不报 unused `[dependencies]`，CI 用 `cargo check --workspace --lib --bins` 或全目标检查。
- **feature 是加性的**，且在解析与构建中会被合并/统一（同一个依赖被多个路径启用不同 feature，则取并集）。因此：
  - 不要设计“打开 feature A 就关闭能力 B”的互斥 feature；应当用新增 feature 表达增加能力。
  - `default-features = false` 只影响“当前这一次依赖声明”的默认 feature，依赖方也不应依赖某些 feature 一定关闭；如果某功能可选，把代码用 `#[cfg(feature = "...")]` 隔离并在 CI 测 feature 组合。
  - 用 `dep:` 语法可让可选依赖不自动暴露同名 feature；用 `cargo tree -e features -i some-crate` 看某个 feature 被谁启用，用 `cargo tree -d` 看重复版本。
- **MSRV**：`rust-version` 参与依赖解析（MSRV-aware resolver，Cargo 1.84 起默认，在 edition 2024 的 resolver 3 中进一步默认化）。引入新语法（例如 TOML 1.1 的多行 inline table 需要 Cargo 1.94+ 的解析器）会抬高 MSRV；发布库时用 `cargo msrv`/CI 最低版本任务验证，不要只在本机最新版测试。
- **安全与供应链**：`cargo deny check`（许可证、公告、重复版本）、`cargo audit`（RustSec 公告）、`cargo udeps`（需 nightly）或 1.100+ 内置 unused deps；`.cargo/config.toml` 可设依赖冷却期：

```toml
# .cargo/config.toml（Cargo 1.100+）
[registry]
global-min-publish-age = "3 days"   # 新版本发布后 3 天内不作为新解析候选
```

- **1.100 的 Cargo 变化**：`min-publish-age` 只影响解析；`cargo install` 忽略它，且 1.100 起 `cargo install` 默认使用 `.crate` 包内已有 `Cargo.lock`（`--locked` 变为无操作）；中间构建目录改用按构建步骤组织的新布局，不要依赖 `target/` 内部布局，使用 `cargo metadata`/JSON 消息定位产物；1.96 修复了针对第三方 registry 的两个 Cargo 公告（crates.io 用户不受影响），但如果你自建 registry 应关注 tarball 解压符号链接与认证 URL 问题。
- **1.97 的 warning 策略**：`[build] warnings = "deny"` 或环境变量 `CARGO_BUILD_WARNINGS=deny` 控制 rustc lint warning 是否让构建失败，不失效缓存；它不等价于 `RUSTFLAGS=-Dwarnings`（后者也影响依赖并改变缓存 key）。链接器输出在 1.97 后默认作为 `linker_messages` lint 显示，干扰时在 `[lints.rust]` 设 `linker_messages = "allow"`。
- **`build.rs`**：输出 `cargo::rerun-if-changed=...`、`cargo::rustc-link-lib=...`、`cargo::rustc-cfg=...`；读取 `OUT_DIR`、`CARGO_CFG_TARGET_OS`、`CARGO_PKG_VERSION`。只在需要原生链接/代码生成时使用；能纯 Rust 完成就不加 build script 和 proc-macro。

### 7.3 命令与工具速查

| 目的 | 命令 / 工具 |
| --- | --- |
| 快速类型检查 | `cargo check --all-targets` |
| 运行 / 发布构建 | `cargo run --release`、`cargo build --release` |
| 测试 | `cargo test`；只跑某测试 `cargo test name -- --nocapture`；doc test `cargo test --doc` |
| 格式与 lint | `cargo fmt --all --check`；`cargo clippy --all-targets --all-features -- -D warnings` |
| 文档 | `cargo doc --open`；文档示例即 doctest，库的公开 API 应有示例 |
| 依赖分析 | `cargo tree -e features -i dep`、`cargo tree -d`、`cargo machete`/cargo udeps |
| 依赖升级与锁定 | `cargo update -p dep`、`cargo update --precise`、CI 用 `cargo build --locked`；应用提交 `Cargo.lock` |
| 基准与剖析 | `criterion` 微基准；`cargo flamegraph`/perf；`dhat` 或 heaptrack 看分配 |
| 未定义行为检查 | `cargo +nightly miri test`（cargo miri）；`loom` 测并发原语；`cargo fuzz`/`proptest` 测边界 |
| 其他 | `cargo expand` 看宏展开；`cargo nextest run` 更快隔离测试；`cargo semver-checks` 检公开 API 兼容性；`rust-analyzer` 常驻 |
| 工具链固定 | `rust-toolchain.toml` 写 `channel = "1.85.0"`（或 stable），`rustup show` 检查当前 override |

:::callout warn 依赖与 feature 的坑
- **`cargo test` 会为 test target 启用 dev-dependencies**，而 `cargo check` 不会；所以有些编译错误只在测试时出现。
- 库的 `Cargo.toml` 不要写死 `panic = "abort"` 或 `opt-level` 假设；profile 由最终二进制决定。**不要**把 `Cargo.lock` 用于库的发布包（默认被排除）；应用和二进制应提交锁文件并用 `--locked`。
- `#[cfg(test)]` 的代码不会在普通依赖编译中启用；测试里 `unwrap()` 可以接受，生产路径要处理错误。
- 新增依赖前先问：`std` 或现有依赖能否完成？新依赖审查 license、MSRV、维护状态、默认 feature、传递依赖与 `unsafe`/build script 面积，并锁定版本或启用 `min-publish-age`。
:::

## 08 · Unsafe 与 Nomicon 核心 {#unsafe}

<span class="version-tag">进阶 · 2024 新规 · 1.88 naked · 1.95 MaybeUninit 转换 · 1.99 裸指针布局/变参 · 1.100 Allocator/conjure_zst</span>

### 8.1 unsafe 的边界与五类操作

`unsafe` 块不“关掉编译器检查”，它只允许五类操作：

1. 解引用裸指针 `*const T` / `*mut T`；
2. 调用 `unsafe fn` / `unsafe` 方法（包括 `extern` 块中的外部函数）；
3. 访问或修改 `static mut`（2024 禁止直接对它取引用，见下）；
4. 实现 `unsafe trait`（`Send`/`Sync`、`GlobalAlloc`、`Allocator` 等）；
5. 访问 `union` 字段。

**安全函数不能通过 `unsafe` 块把 UB 暴露给安全调用者**（unsound）。一个 `unsafe fn` 必须写明调用者要满足的前置条件（`# Safety` 文档 + SAFETY 注释）；一个 `pub unsafe fn` 自身也要检查其余前置条件，不能把责任全部推给调用者。**不要用 `unsafe` 做性能优化，除非有 profile 证据**。

- **`unsafe_op_in_unsafe_fn`**：2024 Edition 默认 warn。即便在 `unsafe fn` 内，也要把每个危险操作放进 `unsafe { ... }` 并在 `SAFETY:` 注释中说明依赖哪个不变量。这是为了让 unsafe 块保持小、可审查。新项目建议 `[lints.rust] unsafe_op_in_unsafe_fn = "deny"`。
- **2024 的 `unsafe extern` 与 unsafe 属性**：`extern "C" { ... }` 现在必须写成 `unsafe extern "C" { ... }`；`#[no_mangle]`、`#[export_name = "..."]`、`#[link_section = "..."]` 必须写成 `#[unsafe(no_mangle)]` 等。`#[unsafe(naked)]`（1.88 稳定）也是 unsafe 属性，用于手写完整汇编函数体，函数体只能包含一个 `naked_asm!`。
- **`static mut` 直接引用在 2024 默认拒绝**：不要再用 `&mut STATIC` 或 `&STATIC`。推荐原子类型（`AtomicUsize`、`AtomicPtr`）或 `Mutex`/`OnceLock`/`UnsafeCell` 包装；确实需要裸指针时用 `&raw const STATIC` / `&raw mut STATIC` 获取裸指针，再在 `unsafe` 中读写（并自行证明无数据竞争）。Rust 1.99 起文档明确建议不要做 `Box::leak` 后再重建 `Box` 释放的“往返泄漏”；需要手动所有权时用 `Box::into_raw` / `into_non_null` 与对应 `from_raw` / `from_non_null`。

### 8.2 有效值、别名、初始化与 provenance

Unsafe 代码的 soundness 检查清单（先于性能）：

- **有效值（validity）**：`bool` 只能是 0/1；`char` 必须是合法 Unicode 标量；枚举判别式必须合法；引用/`Box`/函数指针不能空；`str`/`String` 必须合法 UTF-8；整数不能是未初始化内存。未初始化的整数、`bool`、引用读取即 UB；`mem::zeroed::<T>()` 只对“全零位模式合法”的类型安全，绝不要用于引用、`NonZero`、枚举或含填充的结构。
- **对齐与解引用**：裸指针解引用要求非空、对齐、指向有效值，且遵守该类型的别名规则。`#[repr(packed)]` 字段可能未对齐：不要对它取 `&`/`&mut`，用 `ptr::read_unaligned`、`ptr::copy_nonoverlapping` 或逐字段复制；需要对齐时换 `repr(C)` + `align`。
- **初始化与 `MaybeUninit<T>`**：`assume_init()` 前必须确认所有字节/字段都已初始化；`assume_init_ref/mut` 只读已初始化部分；`assume_init_read` 会把值移出（原位置逻辑上变为未初始化）；`assume_init_drop` 手动析构。`MaybeUninit<T>` 不需要 `T: Default`，也不会自动 drop。1.93 起切片 `MaybeUninit` 有 `assume_init_ref`/`assume_init_drop` 等；1.95 起 `MaybeUninit<[T; N]>` 与 `[MaybeUninit<T>; N]` 可互相转换。数组用 `[const { MaybeUninit::uninit() }; N]` 初始化，避免要求 `Copy`。
- **别名与 `UnsafeCell`**：`&T` 存在期间，它指向的内存不可被修改（除非通过 `UnsafeCell`），且引用必须始终有效、对齐、指向已初始化值。`&mut T` 必须唯一。Stacked Borrows / Tree Borrows 是编译器团队使用与讨论的别名模型（未完全定稿）；实践上：**不要同时持有同一对象的 `&mut` 与裸指针/其他引用**；从裸指针重建引用时，确保它与现有引用不重叠；尽量用 `&raw mut` 而不是 `&mut` 去获得裸指针。
- **Provenance（来源）**：指针不只是整数，还携带“能访问哪块分配”的来源。把指针转成 `usize` 再转回指针可能丢失来源信息；涉及 FFI 或指针运算时用 `ptr::map_addr` / `addr()` / `with_addr()`，或严格 provenance API（`expose_provenance`、`with_exposed_provenance`、`without_provenance`、`NonNull::from_ref` 等）。1.99 稳定了 `Layout::for_value_raw`、`size_of_val_raw`、`align_of_val_raw`，可对裸指针查询动态大小/布局；但调用者仍需保证指针指向有效值。
- **panic 安全与泄漏安全**：`Vec::set_len` 只能在元素全部初始化后调用；如果先 `set_len` 再写入而中途 panic，`Vec` 会 drop 未初始化元素。用 guard 回滚长度，或先写 `MaybeUninit` 全部成功再统一 `set_len`。`mem::forget` 是安全函数——**unsafe 代码不能假设析构器一定会运行**，否则可能 double free/use-after-free（“泄漏恐慌”）；`ManuallyDrop`、`mem::forget`、`Box::leak` 都会永久跳过 drop。

```rust
use std::mem::MaybeUninit;

let mut slot = MaybeUninit::<String>::uninit();
slot.write(String::from("ready"));
// SAFETY: 上一行已写入一个 String；slot 之后不再被单独使用，所有权移出给 s。
let s = unsafe { slot.assume_init() };
assert_eq!(s, "ready");

let mut nums = [const { MaybeUninit::<u32>::uninit() }; 3];
for (i, slot) in nums.iter_mut().enumerate() {
    slot.write(i as u32 * 10);
}
// SAFETY: 三个槽位均已写入 u32，且都已初始化。
let nums = unsafe { nums.map(|x| x.assume_init()) };
assert_eq!(nums, [0, 10, 20]);
```

### 8.3 Pin、自引用与 Drop

- `Pin<P>` 保证“被指向的值在固定地址上直到 drop 前不被移动”；`Pin<&mut T>`、`Pin<Box<T>>` 是常见形态。`pin!` 宏（1.68+）把值固定到栈上；`Box::pin(v)` 固定到堆上。
- **`T: Unpin`** 是自动 trait，绝大多数类型（`i32`、`String`、`Vec` 等）都是 `Unpin`，此时 `Pin<&mut T>` 几乎无约束，可安全 `get_mut()`。`async` 块/future、含 `PhantomPinned` 的类型是 `!Unpin`；一旦固定，就不能再移动。
- 自己写自引用结构需要在 `Drop` 中维持 pin 不变量：如果结构体实现了 `Drop`，移动一个已固定的值仍可能让字段引用失效；`Drop` 中也不能把被 pin 的字段移出。不要自己写 `unsafe` 的 pin projection 除非你熟悉 “structural pinning” 规则；用 `pin-project`/`pin-project-lite` 宏生成。
- **`Pin` 不是“让值永远不 drop”**：drop 时仍会调用 `Drop::drop`（然后用 `drop_in_place` 释放）；pin 的保证只到“开始 drop / 释放内存”前。`Pin<Box<T>>` 的 `T` 仍可被 drop；`Box::leak` 得到 `&'static mut T` 后值永不 drop，这是另一回事。

```rust
use std::future::Future;
use std::pin::Pin;

// 递归 async fn 的典型签名：返回装箱并 pin 的 Future
fn countdown(n: u32) -> Pin<Box<dyn Future<Output = u32> + Send + 'static>> {
    Box::pin(async move {
        if n == 0 { 0 } else { countdown(n - 1).await + 1 }
    })
}
```

### 8.4 Send、Sync、PhantomData 与型变

| 类型（或包装） | `Send` | `Sync` | 说明 |
| --- | --- | --- | --- |
| `Rc<T>` | 否 | 否 | 非原子引用计数 |
| `Arc<T>` | 若 `T: Send + Sync` | 若 `T: Send + Sync` | 共享只读；`Arc<Mutex<T>>` 才可跨线程改 |
| `Cell<T>` / `RefCell<T>` | 若 `T: Send` | 否 | 内部可变性不提供同步 |
| `Mutex<T>` | 若 `T: Send` | 若 `T: Send` | 独占访问使 `&Mutex<T>` 可共享；`MutexGuard` 通常 `!Send` |
| `RwLock<T>` | 若 `T: Send` | 若 `T: Send + Sync` | 读锁并发；guard 与锁的生命周期绑定 |
| `Atomic*` | 是 | 是 | 原子类型本身提供同步 |
| `UnsafeCell<T>` | 若 `T: Send` | 否 | 禁用 `&` 不可变保证的底层原语 |
| `PhantomData<*const ()>` | 否 | 否 | 手动关闭 auto trait 的常用标记 |

```rust
use std::marker::PhantomData;

// 让类型 !Send + !Sync：声明它不是线程安全的
struct NotThreadSafe {
    _marker: PhantomData<*const ()>,
}
```

| 构造 | 对 `T` 的型变 | 对 `'a` 的型变 | 直觉 |
| --- | --- | --- | --- |
| `Vec<T>`、`Option<T>`、`Box<T>`、`&'a T`、`*const T` | 协变 | 协变 | 生命周期/类型可“缩短”替换 |
| `&'a mut T` | 不变 | 协变 | 可持有 T 并可写，不能换 T 的子类型；生命周期可缩短 |
| `Cell<T>`、`RefCell<T>`、`Mutex<T>`、`UnsafeCell<T>`、`*mut T` | 不变 | — | 可通过内部可变性写入，不能当只读协变用 |
| `fn(&'a T)` | 逆变 | 逆变 | 函数参数位置方向相反；返回类型位置才是协变 |
| `PhantomData<T>` | 协变 | — | 逻辑上拥有 T |
| `PhantomData<&'a T>` | 协变 | 协变 | 逻辑上借用 `&'a T` |
| `PhantomData<fn(T) -> T>` | 不变 | — | 不影响 Send/Sync 与 dropck，仅表达型变 |

- **协变**意味着“需要短引用的地方可以给长引用”（如 `&'static str` 可传给 `&'a str`）；**不变**意味着不能替换（`&mut T`、`Cell<T>`）；**逆变**只出现在函数参数等位置。
- `PhantomData` 同时决定三件事：**型变**、**dropck**（是否按拥有 `T` 检查析构时的生命周期）、**auto traits**（`Send`/`Sync`/`Unpin` 是否随 `T`）。`PhantomData<T>` 表示逻辑上拥有 `T`，是泛型结构体默认首选；若类型只是借用 `&'a T`，写 `PhantomData<&'a T>`。
- **dropck 直觉**：实现 `Drop` 的类型在 drop 时仍可能访问其引用，所以被引用数据至少要活到该值的 drop；`#[may_dangle]`（不稳定）允许放宽，普通库作者不要手写。`ManuallyDrop<T>` 不运行 `T` 的析构。

```rust
// 典型的自定义智能指针骨架（需要 unsafe 时把边界收在一个小模块内）
struct MyBox<T: ?Sized>(*mut T);

impl<T: ?Sized> Drop for MyBox<T> {
    fn drop(&mut self) {
        // SAFETY: 指针来自 Box::into_raw，且 MyBox 独占它；只 drop 一次。
        unsafe { drop(Box::from_raw(self.0)); }
    }
}
```

:::callout danger 常见 UB 清单（省流版）
- 解引用空/悬垂/未对齐/越界裸指针；从裸指针创建引用时不满足别名或有效值要求。
- 读取未初始化内存（包括未初始化的整数、padding 被当成值读取）；`assume_init` 提前调用。
- 数据竞争（两个线程并发访问同一内存且至少一个写）；对 `static mut` 无同步读写。
- 违反 `&T`（不可变）与 `&mut T`（独占）的别名承诺；把 `&mut` 借出的数据交给别的指针使用。
- 释放内存后继续使用；错误配对 allocator/layout 释放；`Vec::set_len` 超过初始化元素数；`ptr::read` 造成双重所有权。
- 让 panic 越过 `extern "C"`；用 `transmute` 生成无效值或错误大小的类型；对 `#[repr(packed)]` 字段取引用。
- 多线程环境下调用 `set_var`/`remove_var`（2024 起为 unsafe，文档明确多线程中应完全避免）。
- 用 `conjure_zst` 凭空伪造了带安全不变量的 ZST token（如锁令牌、sealed 标记）；它和 `transmute` 一样是 unsafe 承诺，不是捷径。
:::

## 09 · FFI、布局与分配器 {#ffi}

<span class="version-tag">进阶 · 1.86 安全 target_feature · 1.89 i128 FFI · 1.99 C 变参 · 1.100 Allocator</span>

### 9.1 FFI 检查清单

1. **布局明确**：跨语言结构体/枚举用 `#[repr(C)]`（或 `#[repr(transparent)]` 包装单个字段）；Rust 默认 `repr(Rust)` 会重排字段、压缩枚举，不能给 C 用。空枚举/非空枚举跨 FFI 语义不同，尽量用整数常量或 `repr(C)` 的显式枚举。`#[repr(packed)]` 传给 C 可能产生未对齐字段，慎用。
2. **类型匹配**：C 的 `int` 用 `c_int`，`size_t` 用 `usize`，`uint32_t` 用 `u32`；`char` 不等于 `c_char`（有符号性因平台而异）；字符串用 `CStr`/`CString`，Rust 的 `&str` 没有 NUL 终止符、可能含 NUL；长度单独显式传；`bool`/枚举作为 C 参数时优先用整数并检查取值，避免 ABI 与非法值问题。
3. **所有权写清楚**：谁分配、谁释放、用什么 allocator 释放；不要把 Rust 的 `String`/`Box` 的指针交给 C 用 `free` 释放。回调里传回的指针，Rust 侧只借用还是接管必须写进契约。`Option<NonNull<T>>`（`FfiOption`）和 `Option<extern "C" fn>` 可表示可空指针/回调。
4. **panic 不能穿过 FFI**：Rust 1.81 起 panic 越过 `extern "C"` 会直接 abort（不再是 UB，但进程退出）；需要返回错误码时，在 `extern "C" fn` 内 `catch_unwind`，用 `AssertUnwindSafe` 包住并转为错误码；`extern "Rust"` 以外的 `extern "C-unwind"` 才允许 unwind 跨越（两边都要支持）。
5. **unsafe extern 与 SAFETY**：2024 的 `extern` 块必须 `unsafe extern "C"`；每处调用都写清安全前提（指针非空？长度正确？生命周期覆盖调用？）。`bindgen` 生成的绑定是起点，不是安全证明。

```rust
use std::ffi::c_char;

// 2024 Edition：extern 块必须写 unsafe extern
unsafe extern "C" {
    fn strlen(s: *const c_char) -> usize;
}

fn main() {
    let s = c"hello";              // 1.77+ C 字符串字面量，类型 &CStr
    // SAFETY: s 指向以 NUL 结尾的有效只读 C 字符串，strlen 不会修改它。
    let n = unsafe { strlen(s.as_ptr()) };
    assert_eq!(n, 5);
}
```

### 9.2 新版本对底层代码的影响

- **`i128` / `u128` 进入 `extern "C"` 函数**（1.89）：不再触发 `improper_ctypes_definitions`，在提供 `__int128` 的平台与 C 的 `__int128` ABI 兼容；但并非所有平台都有，且不保证等同于 `_BitInt(128)`（文档明确说明），跨平台 FFI 仍要查目标 ABI。
- **C 变参函数定义（1.99+）**：以前 Rust 只能调用 C 的 `printf` 类变参函数，1.99 起可以在 Rust 里定义 `unsafe extern "C" fn f(mut args: ...)`，`...` 的类型是 `core::ffi::VaList`，通过 `args.next_arg::<T>()` 读取，类型受 `VaArgSafe` 约束。调用方必须保证参数个数和类型；用错类型是 UB。1.93 起 `naked` 变参函数可用内联汇编定义。
- **`#[target_feature]` 可用于安全函数（1.86+）**：函数可标 `#[target_feature(enable = "avx2")]` 且保持安全，但只能在同样启用了该特性的函数中安全调用；从普通代码调用需 `unsafe` 并先做运行时检测（`is_x86_feature_detected!`）。安全函数带 `target_feature` 后不能被当作普通函数指针/传给不受该特性约束的泛型，避免误用。
- **`naked` 函数（1.88+）**：`#[unsafe(naked)]` 函数体只有一个 `naked_asm!`，不生成序言/尾声，适合中断入口、系统调用包装、特定汇编 stub；与普通 `asm!` 不同，你必须自行保证 ABI 与栈/寄存器约定。
- **裸指针动态布局（1.99+）**：`Layout::for_value_raw`、`mem::size_of_val_raw`、`align_of_val_raw` 可用于裸指针指向的 DST（如 `[T]`、`dyn Trait`）；仍需自行保证指针满足布局查询的前提，且结果只对有效对象有意义。
- **`conjure_zst`（1.100+）**：`std::mem::conjure_zst::<T>()` 是“凭空构造零大小类型值”的明确 unsafe API；许多安全抽象用不可构造的 ZST 作为令牌（如持有 GIL、证明锁已被持有），对这类类型凭空 conjure 会直接破坏安全性。只应在确实知道任何值都满足不变量的 ZST 上使用，替代 `transmute(())` 或 `MaybeUninit::uninit().assume_init()` 的旧黑魔法。

### 9.3 分配器：`GlobalAlloc` 与 `Allocator`（1.100+）

- **旧机制**：`#[global_allocator] static A: MyAlloc = ...;` 实现 `unsafe trait GlobalAlloc`，全局替换所有标准库集合的分配器；用于 jemalloc/mimalloc 等系统级分配器，粒度是“整个程序”。
- **新机制**：1.100 稳定 `std::alloc::Allocator` trait 的核心部分，允许 `Vec<T, A>`、`Box<T, A>` 携带自己的分配器。内建实现有 `Global`、`System`，以及 `&A`、`&mut A`、`Box<T, A>`、`Arc<T, A>`、`Rc<T, A>`（当内部是分配器时）等。`Allocator` 必须支持零大小分配，并明确处理 `allocate` / `deallocate` / `grow` / `shrink` / `allocate_zeroed` 的布局与失效规则；它是 `unsafe trait`，写自定义实现前先读完整的安全契约并用 Miri 检查。

```rust
use std::alloc::{Global, System};

// 1.100+：集合可以单独指定分配器类型；默认参数仍是 Global
let v: Vec<u8, Global> = Vec::new_in(Global);
let b: Box<u32, System> = Box::new_in(7, System);
assert_eq!(v.len(), 0);
assert_eq!(*b, 7);
```

- **实际意义**：arena/bump 分配、固定容量池、嵌入式和延迟敏感系统可以把一组对象放进独立分配器，而不是替换全局分配器；容器在 `into_parts()` 时会返回分配器（1.99 的 `Vec::into_parts`/`from_parts`），以便连同分配器一起转移所有权。目前支持自定义分配器的容器主要是 `Vec` 与 `Box`，后续会扩展。
- **兼容性提醒**：`Box` 的某些 impl 泛化到任意分配器后，1.100 中极少数类型推断可能需要显式标注；旧代码若出现新的推断错误，先看是否涉及 `Box<T, A>` 默认参数推断。
- **`DropGuard`（1.100+，safe）**：不想为一个清理动作专门写 `Drop` 类型时，用 `mem::DropGuard::new(value, |value| { ... })` 包装值；drop 时执行闭包并消耗值，期间可 `Deref`/`DerefMut` 访问内部值；`DropGuard::dismiss(guard)` 取消清理并拿回值。它适合“失败回滚/退出时打印/临时覆盖”这类短生命周期逻辑：

```rust
use std::mem::DropGuard;

let mut nums = vec![1, 2, 3, 4];
let len = nums.len();
{
    let mut guard = DropGuard::new(&mut nums, move |v| v.truncate(len));
    guard.push(5);          // 通过 DerefMut 访问内部 &mut Vec
    // 如果这里出错或提前离开块，guard 会在 drop 时把 nums 截断回 len
}                           // 正常结束也会执行闭包：nums 恢复为 [1, 2, 3, 4]

let guard = DropGuard::new(nums, |v| println!("dropped with {} items", v.len()));
let nums = DropGuard::dismiss(guard);   // 不执行闭包，拿回原始值
assert_eq!(nums.len(), 4);
```

:::callout note 关于 `DropGuard` 的借用
`DropGuard` 的闭包在 drop 时以 `FnOnce(T)` 取得被包装的值。若包装的是 `&mut Vec`，闭包拿到的是一次 `&mut Vec`，适合回滚；若包装拥有所有权的值，drop 时会把它交给闭包后消失。`dismiss` 是关联函数（`DropGuard::dismiss(guard)`），不是方法，避免与内部值的同名方法冲突。不要用 `mem::forget` 来“取消” guard：那会连同闭包捕获的资源一起泄漏；要拿回值请用 `dismiss`。
:::

<!-- group: 版本专题 -->
## 10 · Rust 2024 Edition 迁移与必知变化 {#edition-2024}

<span class="version-tag">1.85 · 2025-02-20 稳定 · 最低工具链 1.85</span>

Rust 2024 是 1.85.0 稳定的大版本 edition（有史以来改动面最大的一次），edition 按 crate 选择性启用，**升级编译器不会自动切换 edition**。1.85 同时要求 Cargo 识别 `edition = "2024"`；不要用低于 1.85 的 Rust 迁移。下面只列“会改变代码行为或让旧代码编译失败”的部分。

### 10.1 临时值作用域收紧（最容易遇到）

**`if let` 的 scrutinee 临时值**：2021 中临时值可能活到整个 `if let ... else` 结束；2024 中它在进入 `else` 之前（或 then 分支求值完后）就 drop。

```rust
use std::sync::RwLock;

fn set_if_missing(lock: &RwLock<Option<i32>>) {
    if let Some(v) = *lock.read().unwrap() {
        println!("已有值 {v}");
    } else {
        // 2021：读锁临时值活到整个 if let 之后，这里 write() 会死锁
        // 2024：进入 else 前读锁已释放，这里可以加写锁
        *lock.write().unwrap() = Some(1);
    }
}
```

**块尾表达式的临时值**：2024 中尾表达式的临时值会在块结束时、局部变量之前 drop；不再自动延长到下一个临时作用域。

```rust
use std::cell::RefCell;

fn borrowed_len() -> usize {
    let c = RefCell::new(String::from("hello"));
    c.borrow().len()
    // 2021：E0597（临时 Ref 比 c 活得久）；2024：OK（先 drop 临时 Ref，再 drop c）
}

// 反方向：2021 能编译，2024 报错——临时 String 在块尾就 drop 了
// let n = { &String::from("1234") }.len();
// 修复：让拥有所有权的值活得足够久
let s = String::from("1234");
let n = s.len();
```

迁移时不要机械照搬旧行为：2024 的新语义通常才是你想要的（少死锁、少悬垂借用）；如果旧代码依赖延长生命周期的语义，把拥有所有权的值绑定成局部变量，或调整块边界。

### 10.2 RPIT 生命周期捕获：返回 `impl Trait` 默认捕获所有输入生命周期

2024 中，返回位置 `impl Trait` 的隐藏类型可以使用作用域内**所有**泛型参数（包括所有生命周期参数）；2021 只捕获出现在约束中的生命周期（类型参数此前就已捕获）。好处是经典“Captures 技巧/outlives 技巧”不再需要；代价是返回迭代器/借用类型会更久地借用输入。

```rust
fn indices(slice: &[i32]) -> impl Iterator<Item = usize> {
    0..slice.len()
}

fn main() {
    let mut data = vec![1, 2, 3];
    let it = indices(&data);
    data.push(4);                    // 2021：可编译；2024：E0502，data 被 it 借用
    println!("{:?}", it.collect::<Vec<_>>());
}
// 2024 精确关闭捕获（不借用 slice）：
// fn indices(slice: &[i32]) -> impl Iterator<Item = usize> + use<> { 0..slice.len() }
```

- `use<..>`（精确捕获）在 1.82 稳定，所有 edition 可用；**必须列出作用域内所有类型参数和 const 泛型参数**，生命周期参数可按需列出或不列。例如 `fn f<'a, T>(x: &'a (), y: T) -> impl Sized + use<'a, T> { (x, y) }`；如果完全不需要捕获，写成 `use<>`（仅当函数没有需要列出的类型参数时）。`use<..>` 在 trait 的 RPITIT 中自 1.87 支持。
- 迁移 lint `impl_trait_overcaptures` 会在 `cargo fix --edition` 时保守地插入 `use<>` 以保持 2021 语义；**请逐个审查**：多数情况下直接删掉多余的 `use<>`、接受 2024 默认更好，否则函数以后想在新版里用输入生命周期会被 `use<>` 卡住。
- 旧代码里为了让隐藏类型捕获生命周期而写的 `T: 'a` 约束现在通常可以删掉；如果调用方报“生命周期不够长”，先确认返回类型是否真的需要借用输入。

### 10.3 Match ergonomics 限制

2024 不允许在“默认绑定模式不是 move”的位置写 `mut` / `ref` / `ref mut`，也不允许在那里写 `&` / `&mut` 引用模式；这些写法只能出现在**完全显式**的模式前缀之后。目的不是禁用 match ergonomics，而是避免 `mut` 意外改变绑定模式。

| 2021 合法 | 2024 报错原因 | 2024 写法 |
| --- | --- | --- |
| `let [x, mut y] = &[(), ()];` | 默认模式已是 `ref`，不能写 `mut` | `let &[ref x, mut y] = &[(), ()];` |
| `let [ref x] = &[()];` | 默认模式已是 `ref`，`ref` 冗余 | `let [x] = &[()];` 或 `let &[ref x] = &[()];` |
| `let [&x, y] = &[&(), &()];` | 默认模式不是 move，不能写 `&` | `let &[&x, ref y] = &[&(), &()];` |

迁移：`cargo fix --edition` 会调用 `rust_2024_incompatible_pat` lint 改写为完全显式模式；也可以手动 `#![warn(rust_2024_incompatible_pat)]` 查找。新写代码时：一旦用了隐式解引用，就不要再写 `ref`/`mut` 来“修类型”，先显式写出 `&` 层。

### 10.4 unsafe 规则收紧（务必逐行审查）

| 2021 写法 | 2024 要求 |
| --- | --- |
| `extern "C" { fn f(); }` | `unsafe extern "C" { fn f(); }` |
| `#[no_mangle]`、`#[export_name = "..."]`、`#[link_section = "..."]` | `#[unsafe(no_mangle)]`、`#[unsafe(export_name = "...")]`、`#[unsafe(link_section = "...")]` |
| `unsafe fn f() { *p }`（隐式 unsafe 函数体） | 函数体内逐块写 `unsafe { *p }`；`unsafe_op_in_unsafe_fn` 默认 warn |
| `static mut N: u32 = 0;` 然后 `&N`、`&mut N` 或 `N += 1` | 直接生成 `static mut` 引用默认拒绝；用原子/同步类型，或 `&raw const`/`&raw mut` 后显式解引用 |
| `std::env::set_var(k, v)`（安全函数） | 2024 中为 `unsafe fn`；且文档明确多线程程序中不应调用 |
| `CommandExt::before_exec` | 2024 中为 `unsafe fn`（早已推荐 `pre_exec`） |

```rust
use std::ffi::c_char;

unsafe extern "C" {
    fn puts(s: *const c_char) -> i32;
}

#[unsafe(no_mangle)]
pub extern "C" fn add(a: i32, b: i32) -> i32 { a + b }

static mut COUNTER: u32 = 0;

fn bump() {
    // SAFETY: 示例为单线程；真实多线程程序请改用 AtomicU32，不要这样共享 static mut。
    unsafe { *(&raw mut COUNTER) += 1; }
}

/// # Safety
/// `p` 必须指向一个有效、已初始化、对齐的 `u8`，且在返回前保持有效。
unsafe fn read(p: *const u8) -> u8 {
    // SAFETY: 由调用方按 # Safety 保证。
    unsafe { *p }
}
```

注意：`cargo fix --edition` 只会给 `set_var` 等调用套上 `unsafe` 并留下 TODO，**它无法验证线程安全**；`&raw mut` 也不会让无同步的 `static mut` 访问变得正确。2024 的这些改动只是把责任显式化，soundness 仍由你证明。

### 10.5 其他语言变化

- **never type fallback**：2024 中 never type fallback 已是 `!`；1.100 起**旧 edition 也改成 `!`**，这是超出 2024 edition 的破坏性变化，见 §11。迁移到 2024 时若遇到“推断类型变化/更少 `()`”，通常是它。
- **宏片段说明符**：2024 中 `expr` 片段也可以匹配 `const { ... }` 与 `_` 表达式；保留旧行为用新增的 `expr_2021`。`cargo fix --edition` 会把所有 `$x:expr` 改成 `$x:expr_2021` 以保持旧规则——**大多数 crate 应撤销这个改动**，除非确实存在与 `const $x:expr` 等规则重叠的匹配歧义（需手动检查）。
- **`missing_fragment_specifier` 变成硬错误**：`macro_rules!` 中 `$x` 必须写片段类型（`$x:expr`、`$x:ident`、`$x:tt` 等），不能再省略。
- **`gen` 成为保留关键字**：升级后变量/函数名叫 `gen` 的代码要改成 `r#gen`（或重命名）。`gen` 块（生成器）本身仍未稳定，不要依赖 nightly 语法。
- **保留语法**：`#"foo"#` 风格的字符串字面量与 `##` token 被保留给未来，升级后相关宏/代码可能需要调整。
- 其余（`box` 模式不再语法允许、`Future`/`IntoFuture` 进 prelude、`Box<[T]>` 的 IntoIterator）属于低频或正向变化，见下节。

### 10.6 标准库、Cargo 与工具链变化

| 领域 | 2024 变化 | 你需要注意什么 |
| --- | --- | --- |
| prelude | 新增 `Future`、`IntoFuture` | 2024 中可直接写 `Future`；显式 `use std::future::Future` 仍无害 |
| `Box<[T]>` | `boxed_slice.into_iter()` 现在消耗 Box、产出 `T` | 2021 中该方法自动借用、产出 `&T`；需要引用时明确写 `iter()` 或 `(&*boxed).into_iter()` |
| 环境变量 | `env::set_var`、`env::remove_var` 在 2024 为 unsafe | 只在确实能保证单线程时用；给子进程设置环境用 `Command::env/env_remove` |
| Cargo | 默认 resolver 3：MSRV 感知依赖解析；移除过时键名；继承依赖的 `default-features` 规则变化 | 检查 `Cargo.toml` 旧键与 workspace 依赖继承；最好在根 `[workspace]` 写 `resolver = "3"` |
| rustdoc | doctest 合并为一个可执行文件；嵌套 `include!` 相对路径行为变化 | 合并后 doctest 间全局状态可能相互影响，别依赖每个 doctest 独立进程 |
| rustfmt | 引入 style edition（`style_edition = "2024"` 等） | 格式差异变大时应单独提交格式化 commit，避免与逻辑改动混在一起 |

### 10.7 迁移清单（按顺序做）

1. 先提交/清空工作区；升级工具链到当前稳定版（至少 1.85；建议直接 1.100.1）：`rustup update stable`，`rustc --version` 确认。
2. 先不改 edition，运行完整测试/检查作为基线：`cargo test --workspace --all-features`、`cargo clippy --workspace --all-targets`。
3. 运行 `cargo fix --edition --workspace --all-targets`（必要时加 `--allow-dirty`/`--allow-staged`，但务必先提交）。它会做保守改写：插入 `use<>`、把宏改为 `expr_2021`、把 2024 的模式改写成完全显式、为 `set_var` 加 `unsafe`。
4. 把各 crate 的 `Cargo.toml` 改为 `edition = "2024"`（并补 `rust-version = "1.85"` 或项目实际 MSRV）。**逐项审查**自动改写：删除多余的 `use<>`、还原不应改的 `expr`、补齐 `SAFETY` 注释、把 `static mut` 改成正确的同步原语。
5. `cargo check --workspace --all-targets --all-features`；重点检查 E0502/E0597/E0716（RPIT 与临时值）、match 模式、unsafe 块。
6. 运行 `cargo clippy --workspace --all-targets --all-features -- -D warnings`、`cargo fmt --all --check`、`cargo test --workspace --all-features`、doc tests；按项目支持矩阵测试 feature 组合与目标平台。
7. 因为 1.100 的 never type fallback 对所有 edition 生效：先 `cargo update` 更新依赖，再处理 `dependency_on_unit_never_type_fallback` / `never_type_fallback_flowing_into_unsafe` 报错（显式类型标注或 turbofish，不要一上来就 `allow`）。
8. 公开发布的库：提升 edition 会把 MSRV 提到 1.85，写进 changelog；检查下游可能依赖的公开 API 是否受 RPIT 捕获、`IntoIterator`、`impl Trait` 边界影响。

## 11 · Rust 1.85 → 1.100 变化时间线与新能力 {#releases}

<span class="version-tag">核验于 2026-12-19 · 最新稳定 1.100.1 · 1.101.0 预计 2026-12-24（beta）</span>

### 11.1 一页时间线

| 版本 | 发布日期 | 最值得记住的变化 |
| --- | --- | --- |
| 1.85.0 | 2025-02-20 | **Rust 2024 Edition 稳定**；**async 闭包** `async \|\| {}` 与 `AsyncFn*`；`Future`/`IntoFuture` 进 2024 prelude |
| 1.86.0 | 2025-04-03 | **trait object 上溯**到 supertrait；`#[target_feature]` 可标注安全函数；切片/`HashMap` 的 `get_disjoint_mut`；`next_up/next_down`；`-O` 等价 `opt-level=3` |
| 1.87.0 | 2025-05-15 | `io::pipe`；trait 中返回位置 `impl Trait` 的 `use<..>`；`Vec::with_capacity` 保证实际至少分配请求量；`asm_goto` |
| 1.88.0 | 2025-06-26 | **let chains（仅 2024 Edition）**；`#[unsafe(naked)]` 裸函数；`cfg(true)`/`cfg(false)`；Cargo 自动 GC 缓存；`HashMap`/`HashSet::extract_if` |
| 1.89.0 | 2025-08-07 | `File::lock/lock_shared/try_lock` 文件锁；`Result::flatten`；`NonNull::from_ref/from_mut`；`i128/u128` 可用于 `extern "C"`；`x86_64-apple-darwin` 开始降级 |
| 1.90.0 | 2025-09-18 | `x86_64-unknown-linux-gnu` 默认改用 LLD 链接器；`cargo publish --workspace`；`x86_64-apple-darwin` 降为 Tier 2 with host tools（不再保证完整测试通过） |
| 1.91.0 | 2025-10-30 | 整数 **`strict_*` 运算**（release 下溢出也 panic）；`Duration::from_mins/from_hours`；`aarch64-pc-windows-msvc` 升 Tier 1；悬垂裸指针 lint 默认警告；BTreeMap/BTreeSet `extract_if` |
| 1.92.0 | 2025-12-11 | never type fallback 相关 future-compat lint 默认拒绝；Linux 上 `panic=abort` 仍生成 unwind 表；`Box/Rc/Arc::new_zeroed*`；`RwLockWriteGuard::downgrade` |
| 1.93.0 | 2026-01-22 | `std::fmt::from_fn`；`Vec/String::into_raw_parts`；切片的 `MaybeUninit` 方法；`asm!` 内语句可加 `cfg`；musl 升级 1.2.5；全局分配器可用 TLS |
| 1.94.0 | 2026-03-05 | `slice::array_windows`（定长窗口）；`LazyCell/LazyLock` 的 `get/get_mut/force_mut`；Cargo 配置 `include`、TOML 1.1 解析；AVX512FP16/NEON fp16 intrinsics |
| 1.95.0 | 2026-04-16 | **`cfg_select!`**；**match 分支的 `if let` guard**；`MaybeUninit<[T; N]>` 与数组互转；`core::range` 新范围类型；`Atomic*::update`；`Vec::push_mut/insert_mut` |
| 1.96.0 | 2026-05-28 | `assert_matches!`/`debug_assert_matches!`（不在 prelude，需手动导入）；wasm 未定义符号改为链接错误；Cargo 修复第三方 registry 两个安全问题 |
| 1.97.0 | 2026-07-09 | 符号修饰 v0 默认启用；Cargo `[build] warnings` 与 `linker_messages` 默认显示；整数 `bit_width`、`highest_one`、`lowest_one`、`isolate_*` |
| 1.98.0 | 2026-08-20 | 浮点 `algebraic_add/sub/mul/div/rem`；**`format_into` + `NumBuffer`**；`str::substr_range`/`subslice_range`；`String::from_utf16le/be`；`strip_circumfix`；`std::range::legacy` |
| 1.99.0 | 2026-10-01 | **可在 Rust 中定义 C 变参函数**；`Layout::for_value_raw`、`size_of_val_raw/align_of_val_raw`；`Vec::into_parts/from_parts`；`Box::into_non_null/from_non_null`；`File` 时间设置；`Box::leak` 反模式说明 |
| 1.100.0 | 2026-11-12 | **never type `!` 稳定**（`Infallible` 成为 `!` 别名，fallback 在所有 edition 改为 `!`）；**`Allocator` API**；**`DropGuard`**；`conjure_zst`；Cargo `unused_dependencies` lint、`min-publish-age`、`cargo install` 用包内锁、新构建目录布局；`Box/Rc/Arc::map`、`Box::take` |
| 1.100.1 | 2026-11-27 | 修复 1.100.0 中部分类型未被推断为 `Iterator` 的回归；**当前最新稳定版** |
| 1.101.0 | 2026-12-24（计划） | 核验日仍为 beta；`releases.rs` 列出的待稳定项包括 `slice_split_once`、`{Rc, Arc}::is_unique` 等，**发布前不要依赖**，以 12 月 24 日官方公告为准 |

> 说明：表中把“语言/库稳定”压缩为日常开发最可能用到的条目；版本号与日期来自 Rust 官方博客、Rust Release Notes 与 releases.rs，核验日期 2026-12-19。部分平台支持（Tier 调整）与构建系统内部变化不逐条列出，升级前看对应版本公告的 Compatibility Notes。

### 11.2 最值得马上用起来的几个新能力

**let chains（1.88，仅 2024 Edition）**：把多个 `let` 模式与布尔条件串在一个 `if`/`while` 里，省掉右金字塔和 `if let` 嵌套。`match` 里的 `if let` guard 则是 1.95，且 guard **不参与穷尽性检查**。

```rust
// 2024 Edition + 1.88+：let chains
if let Some(user) = users.get(&id)
    && user.active
    && let Some(role) = &user.role
{
    println!("{role}");
}

// 1.95+：match 分支的 if-let guard；仍需兜底分支
match input {
    Some(s) if let Ok(n) = s.parse::<u32>() => println!("{n}"),
    Some(_) => println!("不是数字"),
    None => {}
}
```

**`cfg_select!`（1.95+）**：标准库内置的编译期分支选择，用法接近 `cfg-if` crate；匹配第一个为真的 `cfg` 谓词，可带 `_` 兜底，谓词不写 `cfg(...)` 外壳，因此 `cfg-if` 依赖常可去掉。

```rust
cfg_select! {
    target_os = "windows" => {
        fn os_name() -> &'static str { "windows" }
    }
    unix => {
        fn os_name() -> &'static str { "unix" }
    }
    _ => {
        fn os_name() -> &'static str { "other" }
    }
}
```

**`assert_matches!`（1.96+）**：断言值匹配模式，失败时打印 `Debug` 值（比 `assert!(matches!(..))` 信息多）；`debug_assert_matches!` 只在 debug 断言开启时生效。宏没有进 prelude，避免与生态里的同名宏冲突，所以需要 `use std::assert_matches;`。

```rust
use std::assert_matches;

let res: Result<i32, &str> = Ok(7);
assert_matches!(res, Ok(1..=9));
```

**`get_disjoint_mut`（1.86+）**：一次借出多个不相交元素的可变引用，绕开“同一容器不能同时有两个 `&mut` 元素”的经典问题；失败返回错误而不是 panic。切片、`HashMap` 等都有。

```rust
let mut scores = [10, 20, 30, 40];
if let Ok([a, b]) = scores.get_disjoint_mut([0, 2]) {
    std::mem::swap(a, b);          // 交换第 0 与第 2 个元素
}
assert_eq!(scores, [30, 20, 10, 40]);

use std::collections::HashMap;
let mut map = HashMap::from([("a", 1), ("b", 2), ("c", 3)]);
if let Ok([x, y]) = map.get_disjoint_mut(["a", "c"]) {
    *x += 10;
    *y += 30;
}
assert_eq!(map["a"], 11);
assert_eq!(map["c"], 33);
```

**`DropGuard`（1.100+）与 `!`（1.100+）**：`DropGuard` 已在 §09 示例；`Result<T, !>` 与 `Infallible` 的用法见 §02。两者都是 1.100 最值得记住的稳定项。

**数字与字符串的小工具**：`Duration::from_mins(5)`/`from_hours(2)`（1.91）比手算秒数清晰；`strict_add` 等（1.91）让“这里绝不能溢出”不受 release 影响；`format_into(&mut NumBuffer)`（1.98）替代为整数格式化引入 `itoa`；`s.trim_prefix("...")`/`trim_suffix`（1.100）只在前后缀存在时去掉（与 `strip_prefix` 的 `Option` 语义不同，`trim_*` 返回 `&str`）；`str::substr_range`（1.98）把借来的子串还原为源串字节区间，适合解析器错误定位。

```rust
let mut buf = core::fmt::NumBuffer::new();   // 1.98+
let text = 42u64.format_into(&mut buf);
assert_eq!(text, "42");

assert_eq!("../data/file.txt".trim_prefix("../"), "data/file.txt"); // 1.100+
assert_eq!("name.rs".trim_suffix(".rs"), "name");                   // 1.100+
```

**异步与并发**：`async` 闭包与 `AsyncFn*`（1.85）让高阶异步函数签名更自然；`AsyncFn` 可借用环境与参数，不再需要手写 `for<'a> Fn(&'a T) -> impl Future` 或 `Box::pin` 包装。`Atomic*::update` / `try_update`（1.95）提供 CAS 循环的便捷封装，避免手写 `fetch_update` 的样板。`File::lock`（1.89）和 `io::pipe()`（1.87）补齐标准库基础设施，但文件锁在不同平台的语义差异较大（例如 Solaris 的实现因语义不符在 1.98 被移除），跨平台锁文件请先读文档并测试。

### 11.3 工具链、平台与兼容性（升级前扫一眼）

- **构建与链接**：1.90 起 `x86_64-unknown-linux-gnu` 默认使用 LLD；1.96 起最低外部 LLVM 为 21，1.101 beta 提到 22；1.97 起符号修饰默认 v0（更利于 demangle 与泛型参数展示，但依赖旧符号名/工具链的脚本可能受影响）；1.97 起链接器输出默认作为 `linker_messages` lint 显示。
- **平台支持**：`x86_64-apple-darwin` 从 1.89/1.90 降为 Tier 2 with host tools；`i686-pc-windows-gnu` 在 1.88 降为 Tier 2（1.100 起为无 host tools 的 Tier 2）；`aarch64-pc-windows-msvc` 1.91 升 Tier 1。静态 musl 目标 1.93 升级到 musl 1.2.5（DNS 解析改进，但极老依赖需更新 `libc`）。做嵌入式/交叉编译时，升级前查目标三连（target triple）的 tier 变化。
- **Cargo**：1.88 自动 GC 旧缓存；1.90 `cargo publish --workspace` 可一次发布整个工作区；1.94 配置支持 `include` 与 TOML 1.1（使用 TOML 1.1 语法会抬高 Cargo/MSRV）；1.97 `[build] warnings = "deny"`（或 `CARGO_BUILD_WARNINGS=deny`）控制构建警告；1.100 引入 `[lints.cargo]`、未使用依赖警告、依赖冷却期 `min-publish-age`、`cargo install` 默认使用包内锁文件、构建目录新布局。CI 里不要解析 `target/` 内部路径，用 `cargo metadata` 或 Cargo JSON 消息。
- **Nightly 前沿（了解即可）**：并行前端、下一代 trait solver 与借用检查器、`gen` 块、更多 `Allocator` 容器集成等仍在推进，未进入 1.100 稳定公告的能力不要写进生产代码；nightly 特性会变，查 The Unstable Book 与 tracking issue 为准。

<!-- group: 实战与自测 -->
## 12 · 编译错误速查：看到报错先想哪条 {#errors-cheatsheet}

<span class="version-tag">高频 · 先读 help 里的具体类型，再看下表</span>

### 12.1 所有权、借用与生命周期

| 错误 / 症状 | 典型根因 | 最小修复 |
| --- | --- | --- |
| E0382 use of moved value | 值被 move 后又使用：赋给新变量、传入按值函数、`for` 消耗了集合、`move` 闭包捕获 | 改为借用（`&`/`&mut`/`iter()`）；真需要两份所有权再 `clone()`；或让原值最后使用 |
| E0502 cannot borrow as mutable because also borrowed as immutable | 活跃的共享借用还在：变量引用、迭代器、临时 guard、方法返回的 `&` | 缩小借用作用域到最后一次使用；先 `collect` 结果；拆字段；用 `get_disjoint_mut`；注意锁/`RefCell` guard 的作用域 |
| E0499 cannot borrow as mutable more than once | 同时存在两个 `&mut`；常见于缓存了容器元素的 `&mut` 再借用整个容器 | 保存索引而不是引用；`split_at_mut`/`get_disjoint_mut`/`iter_mut`；`mem::take` 后处理；不要在结构体里长期保存内部 `&mut` |
| E0505 cannot move out because borrowed | 值还有活跃借用时被移动（含 `Drop` 类型字段） | 先让借用结束；用 `mem::take`/`replace`/`Option::take` 换出；或调整字段所有权 |
| E0507 cannot move out of borrowed content / index | 试图从 `&` / `&mut` 后面移出非 `Copy` 值（容器索引、`Deref`） | `Option::take`、`mem::replace`、`clone`；消费容器用 `into_iter()` |
| E0597 value does not live long enough | 局部变量/临时值不够活；常见于返回引用、把 guard 留到块尾、2024 临时作用域收紧 | 让数据拥有所有权或先绑定临时值；缩短 guard 作用域；返回 `String`/`Vec` 而不是引用 |
| E0515 cannot return reference to local variable | 返回指向函数内局部值的引用 | 返回拥有所有权的值、索引/区间，或改为由调用方传入数据；`&'static str` 字面量可以 |
| E0716 temporary value dropped while borrowed | `let s = make().as_str()` 这类：临时值语句末被 drop | 先把拥有所有权的值绑定：`let owned = make(); let s = owned.as_str();` |
| E0106 missing lifetime specifier | 结构体/返回引用没有足够信息推断生命周期 | 为输入输出加 `'a` 并按省略规则关联；能改为拥有数据就改拥有 |
| 返回 `impl Trait` 后调用方突然报借用冲突 | 2024 RPIT 默认捕获所有输入生命周期 | 若返回类型确实不借用输入，加 `+ use<>`（有泛型参数时列出所需类型参数）；见 §10.2 |

### 12.2 Trait、类型、异步与其他

| 错误 / 症状 | 典型根因 | 最小修复 |
| --- | --- | --- |
| E0277 trait bound not satisfied | 缺少 `Debug`/`Clone`/`Default`/`Send`/`Sync`/`Sized`/`'static`/`Fn` 等；具体看 `the trait ... is not implemented for ...` 里的类型 | 为本地类型 `derive`；给泛型加约束；需要跨线程则换 `Arc`/`Mutex` 或补 `Send`；`?Sized` 泛型需显式 `T: ?Sized` |
| E0308 mismatched types | `String` 与 `&str`、`&T` 与 `&mut T`、不同整数类型、`Result` 与 `Option`、迭代器 `Item` 不一致 | 看编译器标注的 expected/found；用 `as_str()`/`as_deref()`/`to_string()`、`?` 转换错误，避免无脑 `as` |
| E0119 conflicting implementations | 孤儿规则或重叠的 blanket impl；为 `T` 的通用实现与具体实现冲突 | 用本地 newtype 包装外部类型；收窄泛型约束；减少 blanket impl；不要依赖 nightly specialization |
| E0207 type parameter not constrained | `impl<T> Foo for Bar` 中 `T` 没出现在自类型 trait 参数或关联类型中 | 删除多余参数，或加 `PhantomData<T>` 字段（同时考虑型变、dropck、auto traits） |
| E0433 / E0432 unresolved path / import | 模块路径或 `use` 不对；`mod` 未声明；feature 未启用；edition 路径差异 | 用 `crate::`/`self::`/`super::`；检查 `mod` 与 `#[cfg(feature)]`；读 `help: a similar path exists` |
| `future cannot be sent between threads safely` | 跨 `.await` 持有 `!Send` 值：`Rc`、`RefCell` guard、`std::sync::MutexGuard`、非 `Sync` 引用 | 用块作用域在 await 前释放；换 `tokio::sync::Mutex`；用 `spawn_local` 或 `spawn_blocking`；见 §06 |
| `borrowed data escapes outside of closure/function` | 闭包/`spawn` 要求 `'static`，或返回引用超出参数生命周期 | `move` 闭包并移交所有权；`thread::scope`；`Arc::clone` 后 move；不要把局部引用丢进 `'static` 任务 |
| `trait ... is not dyn compatible` | trait 含泛型方法、返回 `Self`、关联常量、未指定关联类型 | 给不参与 dyn 的方法加 `where Self: Sized`；泛型方法改泛型 trait 参数；明确关联类型；必要时改用枚举 |
| E0599 method not found（表面是迭代器问题） | 缺 trait 导入（如 `use rayon::prelude::*`、`itertools::Itertools`）；类型推断未定；方法属于具体容器而非迭代器 | 导入 trait；先 `collect::<Vec<_>>()` 再调用；给闭包参数标注类型 |
| 语法错误：let chains 不允许 / `gen` 是关键字 | 没切到 2024 Edition，或升级 2024 后变量名叫 `gen` | let chains 需要 `edition = "2024"`（1.88+）；`gen` 改 `r#gen` 或重命名 |
| `Result<_, !>` / `Infallible` 推断变化 | 1.100 never type fallback 从 `()` 变 `!` | 加显式类型标注或 turbofish；先 `cargo update` 升级依赖 |

:::callout tip 读报错的方法
1. 先看**第一个** error，不要先修后面一串级联错误。
2. 找 `expected` / `found`、`help:`、`note:`：编译器经常已经给出最小改法（例如 `use<>`、`consider borrowing here`）。
3. 生命周期错误先画“值在哪里创建、引用在哪里最后使用、在哪里 drop”；借用错误先找“最后一次使用”和临时 guard 的 drop 点。
4. `E0277` 只报“不满足某个 trait”时，先在完整输出里搜索 `help: the trait` 或 `required by a bound`，定位到真正需要修改的具体类型，而不是盲目给所有泛型加约束。
:::

## 13 · 惯用法、性能与代码审查清单 {#idioms-review}

### 13.1 写得像 Rust：高性价比惯用法

- **API 参数用借用，返回按需拥有**：参数优先 `&str`、`&[T]`、`&Path`、`impl Read`/`impl Iterator`；需要存储或跨线程传递时再返回拥有类型。返回值是“借用或拥有二选一”时用 `Cow<'_, str>`。
- **`let ... else` 消掉缩进金字塔**：前置条件不满足就提前返回，后面正常路径保持平坦。
- **`?` + `TryFrom` 代替 `as` 与手动 match**：转换失败可恢复；`as` 只用于位宽/符号语义明确的场景。
- **`entry` API 做“不存在则插入”**，避免 `contains_key` + `insert` 两次查找。
- **用 newtype 表达不变量**：`struct Port(u16)`、`struct UserId(u64)`，把校验集中在构造函数；类型上不可表示的非法状态就不要表示。
- **用枚举表达有限状态**，不要用 `bool` + 若干 `Option` 字段拼状态（“非法状态不可表示”）。
- **公共枚举/结构体考虑 `#[non_exhaustive]`**：允许以后加变体/字段而不破坏下游匹配；代价是下游必须写通配分支。
- **sealed trait 控制扩展**：公开 trait 不打算让外部实现时，用私有模块里的 `Sealed` 作为 supertrait。
- **`#[must_use]` 标在“返回值忽略就可能是 bug”的函数/类型上**；纯查询或消费型函数不要乱标，否则调用方到处 `let _ =`。
- **`Default` + `..Default::default()` 或 builder**：配置结构字段多、可选参数多时，builder 比超长参数列表清晰；小而固定的参数直接用结构体字面量。
- **`#[derive(Debug, Clone, PartialEq, Eq, Hash, PartialOrd, Ord, Default)]` 按需 derive**；不要让 `Ord` 与 `PartialEq` 不一致；不要为省事给含浮点的类型 derive `Eq`/`Ord`。

```rust
use std::borrow::Cow;

fn normalize(input: &str) -> Cow<'_, str> {
    if input.contains(' ') {
        Cow::Owned(input.replace(' ', "_"))
    } else {
        Cow::Borrowed(input)        // 不需要分配
    }
}

fn parse_port(s: &str) -> Option<u16> {
    let Ok(port) = s.trim().parse::<u16>() else {
        return None;                // 提前返回，正常路径保持平坦
    };
    (port > 0).then_some(port)
}

mod private {
    pub trait Sealed {}
    impl Sealed for super::Widget {}
}
pub trait WidgetExt: private::Sealed {
    fn describe(&self) -> String;
}
struct Widget;
impl WidgetExt for Widget {
    fn describe(&self) -> String { "widget".into() }
}

assert!(matches!(normalize("a b"), Cow::Owned(_)));
assert!(matches!(normalize("ab"), Cow::Borrowed(_)));
assert_eq!(parse_port(" 8080 "), Some(8080));
assert_eq!(Widget.describe(), "widget");
```

### 13.2 性能与资源：先测量，再优化

| 症状 / 目标 | 优先检查 | 常用手段 |
| --- | --- | --- |
| 程序整体慢 | 是否 release？是否在测 debug？瓶颈在 CPU、分配还是 IO | `cargo build --release`；criterion 基准；flamegraph/perf；`std` 分配统计或 heaptrack |
| 热路径分配多 | 每次循环的 `String`、`Vec`、`format!`、`collect` | 预分配 `with_capacity`；复用 buffer（`clear()`）；`write!` 到已有 `String`；`format_into`；`Cow`；`SmallVec`/`ArrayVec`（确有收益时） |
| 克隆多 | 结构体/集合被反复 `clone()` | 传引用；`Arc` 共享只读；`mem::take` 换出；`Cow`；`Arc::make_mut` |
| 迭代器链慢 | 是否真的融合失败、是否中间 `collect` | 让适配器链保持惰性；删除中间集合；`try_fold`/手写循环（仅在 profile 证明时） |
| 多核没用满 | 任务粒度、锁竞争、序列化/IO 瓶颈 | `rayon` 数据并行；分块；减少共享状态；每线程局部累加后合并 |
| 内存峰值高 | 一次读入整个文件、无界 channel、缓存不淘汰 | 流式 `BufReader`；有界 channel；LRU/分片；限制并发数（`Semaphore`） |
| 格式化/数字慢 | `format!`、`to_string` 的热路径 | `format_into` + `NumBuffer`；写 `io::Write`；不追求微优化时保持清晰 |

- **不要默认加 `#[inline(always)]`、`unsafe`、`lto = "fat"` 或用 `HashMap` 换 `BTreeMap` 就更快**；先建立基准（同构建配置、同数据、多次取中位数/方差），再比较。
- **`black_box`**：criterion 基准测试里用 `std::hint::black_box` 阻止编译器把被测代码常量折叠/删除；不要在生产代码里滥用。
- **克隆 `Arc` 成本低但你共享的是不可变数据**；若共享后频繁写，锁竞争或 `Arc::make_mut` 的克隆可能比拷贝更贵。
- **`#[global_allocator]`** 换成 jemalloc/mimalloc 是整体收益手段，先用基准证明分配器是瓶颈；1.100 的 `Allocator` 用于给特定容器指定分配器（arena/bump），不是全局替换的替代品。
- **panic 策略**：release 加 `panic = "abort"` 可减体积/提升优化空间，但 `catch_unwind` 失效、Drop 在 panic 时仍会运行（abort 直接终止）；库不要决定最终二进制的 panic 策略。

### 13.3 Code Review / 自审清单

- **所有权与借用**：有没有用 `clone()` 掩盖设计问题？闭包里捕获是否过大（`move` 了整个 `Arc` 结构而不是所需字段/克隆句柄）？有没有为通过借用检查而保存索引/引用的生命周期风险？
- **错误处理**：库的公开 API 是否泄露 `unwrap`/`expect`/`panic!`？错误是否保留 source 链？`?` 有没有把错误类型吞成字符串导致无法分支？`main` 是否返回正确退出码？
- **panic 边界**：`unwrap` 的每个位置是否有不变量证明？`Drop` 里会不会 panic？FFI/线程边界是否 `catch_unwind`？`Mutex` 中毒处理是否符合预期？
- **并发**：锁顺序是否固定？有没有跨 `.await` 持锁？channel 是否有界、关闭后发送端行为是否处理？共享原子变量的 `Ordering` 是否配对？任务是否会被 Join/回收，取消时状态是否一致？
- **async**：阻塞调用/CPU 密集是否进了 `spawn_blocking`/专用线程？`select!` 分支是否取消安全？超时后是否避免重复提交副作用？spawn 的任务是否可能 panic 而无人观察？
- **unsafe**：每个 `unsafe` 块是否有 `SAFETY:` 注释且只覆盖最小范围？边界是否封装在安全 API 后面？`unsafe impl Send/Sync` 的不变量是否写明？是否有 Miri/loom/fuzz 测试？是否在 `unsafe fn` 内也显式 `unsafe {}`（2024 默认 warn）？
- **数值与字符串**：有没有无依据的 `as` 转换？溢出语义在 release 下是否符合预期（需要时用 `checked_*`/`strict_*`）？字符串切片按字节还是字符？外部输入长度/深度是否设上限（防 DoS）？
- **依赖与 feature**：新依赖是否必要、license 是否允许、是否启用 `default-features = false` 只选所需 feature、MSRV 是否匹配？未使用依赖是否清理（1.100 内置警告）？CI 是否跑最低 Rust 版本和 feature 组合？
- **公开 API 兼容性**：删除/改签名是否破坏 SemVer？公共枚举加变体是否已 `#[non_exhaustive]`？公开类型是否意外暴露第三方具体类型（如 `anyhow::Error` 暴露在库 API 中）？
- **测试**：是否只测了 happy path？边界（空、最大、重复、取消、超时、部分失败）和序列化兼容性有没有覆盖？doctest 是否真的运行？CI 是否 `--locked`、`fmt --check`、`clippy -D warnings`？

## 14 · 自测：25 题检查是否真的捡回来了 {#selftest}

先自己回答，再展开答案。答不出的题回到对应章节；能全部用自己的话讲清楚，基本可以开始写生产代码了。

### A. 所有权、借用、2024 Edition

??? 1. `let s = String::from("a"); let t = s; println!("{s}");` 为什么错？不改逻辑怎么修？
`String` 没有 `Copy`，`let t = s;` 是移动，`s` 失效（E0382）。确实需要两份用 `let t = s.clone();`；只需读就改成 `let t = &s;`，或把 `println!("{s}")` 挪到移动之前。
???

??? 2. `let mut v = vec![1]; let a = &v[0]; v.push(2); println!("{a}");` 报什么？怎么改？
E0502：`a` 的共享借用持续到 `println!`，期间不能可变借用 `v`。把 `println!("{a}")` 移到 `v.push(2)` 之前（NLL 让借用在使用后结束），或拷贝 `let a = v[0];`。
???

??? 3. `fn f() -> &str { let s = String::from("x"); &s }` 错在哪？两种修法。
E0515：`s` 在函数返回时被 drop，不能返回指向它的引用。改为返回 `String`；或让数据由调用方传入 `fn f(s: &str) -> &str`；或返回 `&'static str` 字面量。
???

??? 4. `T: 'static` 是否要求 `T` 放在静态内存里？`Vec<String>` 满足吗？
不要求。`T: 'static` 只表示 `T` 不含非 `'static` 借用。`Vec<String>`、`i32`、`String` 都满足；`&'a str` 只有在 `'a = 'static` 时才满足。
???

??? 5. `let _ = guard;` 和 `let _guard = guard;` 有什么区别？
`_` 不绑定值，值在该语句结束时立即 drop；`_guard` 绑定并在作用域结束时 drop。依赖 Drop 做清理（解锁、flush、回滚）时不能写 `let _ = ...`。
???

??? 6. 2024 Edition 中，下面代码行为有什么变化？`if let Some(v) = *lock.read().unwrap() { ... } else { *lock.write().unwrap() = Some(1); }`
2024 中 `lock.read()` 产生的读锁临时值在进入 `else` 前就被丢弃，`else` 里可以安全获取写锁；2021 中它可能活到整个 `if let` 之后，导致写锁死锁。这也是 2024 收紧张时值作用域的原因。
???

??? 7. `fn indices(slice: &[i32]) -> impl Iterator<Item = usize> { 0..slice.len() }` 在 2024 中对调用方借用有什么影响？如何关闭这种捕获？
2024 默认让返回的 `impl Trait` 捕获所有输入生命周期，因此迭代器存活期间 `slice` 一直被不可变借用，调用方不能再可变借用原数据（E0502）。若返回类型实际不需要借用输入，写成 `-> impl Iterator<Item = usize> + use<>`；有类型参数时必须全部列出（如 `use<T>`）。
???

??? 8. 2024 中 `let [x, mut y] = &[(), ()];` 为什么报错？改成什么？
模式隐式解引用后默认绑定模式是 `ref`，此时不允许在绑定上写 `mut`（也不允许 `ref`/`ref mut` 或引用模式）。改成完全显式：`let &[ref x, mut y] = &[(), ()];`。
???

### B. Trait、泛型与错误处理

??? 9. 返回位置的 `impl Trait` 与 `Box<dyn Trait>` 的核心区别是什么？什么时候必须用 `Box<dyn Trait>`？
`impl Trait` 返回一个具体但不透明的类型，静态分发、无额外堆分配，所有分支必须返回同一具体类型；`Box<dyn Trait>` 擦除类型，动态分发，可放不同具体类型。需要异构集合、递归类型、运行时选择实现，或 trait 不是 dyn 兼容时才需要 `Box<dyn Trait>`（或枚举）。
???

??? 10. 为什么 `trait Repo { async fn get(&self); }` 不能直接拿来做 `Box<dyn Repo>`？在需要 `Send` future 时怎么办？
含 `async fn` 的 trait 产生 RPITIT，不是 dyn 兼容的；且返回 future 默认不保证 `Send`。dyn 兼容可用 `async-trait`（装箱成 `Pin<Box<dyn Future + Send + '_>>`）或手写返回装箱 future；需要泛型上下文中的 `Send` 可用 `trait_variant` 生成 `Send` 版本，或显式定义 `-> impl Future<Output = T> + Send`。
???

??? 11. `?` 在 `Result<T, E>` 上做了什么转换？为什么库不应在公开 API 返回 `anyhow::Error`？
`?` 对 `Err(e)` 执行 `return Err(From::from(e))`（提前返回），所以要求错误类型之间有 `From` 转换。`anyhow::Error` 是类型擦除的错误容器，调用方无法匹配具体错误类型做分支或重试；库应暴露具体错误枚举并实现 `std::error::Error`，应用层再用 `anyhow`/`eyre` 加语境。
???

??? 12. 什么情况下 `panic!` 是合适的？`unwrap()`/`expect()` 什么时候可接受？
panic 适合程序 bug、不变量被破坏、不可能状态（例如已检查过长度后的索引）以及测试/原型；不适合用户输入错误、IO/网络失败、文件缺失、解析失败等可恢复错误。`unwrap` 在测试/原型或前置条件已被代码证明时可用；生产代码更推荐 `expect("说明哪条不变量保证这里不会失败")`，可预期失败返回 `Result`。
???

### C. 并发与 async

??? 13. `async fn` 返回的 future 默认是 `Send` 吗？`tokio::spawn` 报 `future cannot be sent between threads safely` 时怎么查？
不默认保证；只有当 future 在每次 `.await` 期间持有的所有值都 `Send` 时它才 `Send`。查 `!Send` 的来源：`Rc`、`RefCell`/`Ref` guard、`std::sync::MutexGuard`、非 `Sync` 引用、`spawn` 未移入所有权的借用。用块作用域在 await 前释放，或改 `tokio::sync` 锁/`Arc`/`move` 数据，或改用 `spawn_local`。
???

??? 14. 为什么不应跨 `.await` 持有 `std::sync::Mutex` 的 guard？确实需要跨 await 持有时怎么办？
`std::sync::MutexGuard` 不是 `Send`，会让包含它的 future 变成 `!Send`，无法 `tokio::spawn`；而且持锁等待 IO 会阻塞其他任务获取锁。方案：把锁作用域缩到 await 之前；需要跨 await 保护状态时用 `tokio::sync::Mutex`/`RwLock`（guard 是 `Send`）；或者把临界区放进 `spawn_blocking`/独立任务，通过消息传递结果。
???

??? 15. `tokio::select!` 的取消安全（cancel safety）是什么意思？举例说明。
`select!`（以及 `timeout`）会 drop 未完成分支的 future；若该 future 在任意 `.await` 点被 drop 时只留下可恢复/一致的状态，就是取消安全的。`mpsc::Receiver::recv`、`sleep`、`oneshot::Receiver` 是常见安全例子；`read_exact`、`write_all` 等可能已经消费/写入了部分数据的操作通常不是，需查文档的 Cancel safety 小节或自己设计可恢复状态机。
???

??? 16. `AsyncFn(&str) -> usize` 这样的 bound 解决什么问题？它和 `F: Fn(&str) -> Fut` 写法的区别？
`AsyncFn`/`AsyncFnMut`/`AsyncFnOnce`（1.85+）描述“调用后返回 future 的闭包/函数”，future 可以借用闭包捕获的值和参数，并正确表达高阶生命周期；普通 `Fn(&str) -> Fut` 配合 `for<'a>` 很难让 `Fut` 依赖参数生命周期，而 `|| async {}` 又不能让 future 借用闭包捕获。async 闭包 `async || {}` 直接实现 `AsyncFn*`。
???

??? 17. `Pin` 为什么存在？`Unpin` 与它是什么关系？`Box::pin` 和 `pin!` 做什么？
`async` 生成的 future 可能自引用（跨 await 持有引用），移动它会令内部引用悬垂；`Pin` 类型级承诺“被指向的值在 drop 前不再移动”。`Unpin` 是 auto trait，表示该类型即使被 pin 也可以安全移动；绝大多数普通类型是 `Unpin`，`!Unpin` 类型（如多数 future、含 `PhantomPinned` 的类型）必须固定在堆上（`Box::pin`）或栈上（`pin!`）后才能轮询。Pin 的保证到 drop 开始/结束前，之后仍会调用析构。
???

### D. Unsafe、FFI 与新版本

??? 18. `unsafe` 块允许哪些操作？为什么 `unsafe fn` 内还要写 `unsafe {}`？
五类：解引用裸指针、调用 `unsafe fn`/外部函数、访问或修改 `static mut`、实现 `unsafe trait`、访问 union 字段。`unsafe` 块不关闭借用检查；2024 起 `unsafe_op_in_unsafe_fn` 默认警告，要求每个危险操作单独放在 `unsafe {}` 里并附 `SAFETY` 说明，以便审查，也避免把整个函数体默认视为 unsafe。
???

??? 19. `static mut N: u32 = 0;` 在 2024 中怎么改？为什么 `&raw mut` 不是万能解？
2024 默认拒绝对 `static mut` 取引用（`&N`/`&mut N`）。首选改成 `AtomicU32`（或 `Mutex`/`OnceLock` 等同步容器）。单线程或已有外部同步保证时，可用 `unsafe { *(&raw mut N) += 1 }` 获取裸指针再解引用；`&raw mut` 只是避免生成引用，并不会提供同步，多线程无同步访问仍是数据竞争 UB。
???

??? 20. `MaybeUninit<T>` 什么时候可以调用 `assume_init`？`ManuallyDrop`/`mem::forget` 对 unsafe 代码意味着什么？
只有在 `T` 的所有字段/字节都已初始化且值对 `T` 合法（并且别名/所有权条件满足）时才能 `assume_init`；否则是 UB。`mem::forget` 是安全函数，所以 unsafe 代码必须假设析构器可能永不运行（泄漏安全）：不能用“Drop 一定会清理”来维持内存安全（例如 `Vec::set_len` 前必须保证即使 panic/泄漏也不 drop 未初始化元素）；`ManuallyDrop` 让我们显式控制 drop，忘记 drop 只会泄漏。
???

??? 21. 1.100 稳定的 `!` 是什么？`Infallible` 现在是什么？never type fallback 变化会影响旧 edition 吗？
`!` 是从不返回的发散计算类型（`return`、`break`、`panic!`、`loop {}` 等），可强制转换为任意类型；`Result<T, !>` 只可能是 `Ok`，用来表达不可能失败的 `Result`。1.100 起 `Infallible` 是 `!` 的类型别名。fallback 规则从 `()` 改为 `!` 在 2024 Edition 已生效，1.100 把同样的变化应用到 2015/2018/2021，所以旧 edition 也可能出现新的类型推断错误（多数通过升级依赖、显式类型标注或 turbofish 解决）。
???

??? 22. `Allocator` 与 `GlobalAlloc` 有什么区别？`Vec<T, A>` 的默认分配器是什么？
`GlobalAlloc` 配合 `#[global_allocator]` 替换整个程序的标准库分配器；1.100 稳定的 `Allocator`（`unsafe trait`）允许每个容器携带分配器（当前主要是 `Vec`、`Box`），支持 `allocate`/`deallocate`/`grow`/`shrink` 等操作；`Global` 是默认分配器，`System` 是系统分配器；`Vec<T>` 等价于 `Vec<T, Global>`。
???

??? 23. `Box::leak` 返回 `&'static mut T`，之后能否 `Box::from_raw` 把它释放？官方建议是什么？
不是 UB，但自 1.99 起标准库文档**不建议**再做“泄漏后再重建 Box 释放”的往返，因为它与优化和自定义分配器的交互有隐患。需要长期借用又永不释放可保留 `leak`；需要手动转移/恢复所有权时用 `Box::into_raw`/`from_raw` 或 `Box::into_non_null`/`from_non_null`；不要用 `mem::forget` 来取消 `DropGuard`（用 `DropGuard::dismiss`）。
???

??? 24. Rust 的 `extern "C" fn` 被 C 调用时内部 panic 会怎样？怎么把错误传回 C？
Rust 1.81 起 panic 跨 `extern "C"` 边界会直接 abort（避免 unwind 穿过不兼容 ABI 的 UB），不能靠外层 C 代码恢复。如果需要返回错误码，在函数体内用 `std::panic::catch_unwind(AssertUnwindSafe(|| { ... }))` 捕获并映射成错误码，同时确保 FFI 函数本身不把 panic 泄漏出去。
???

??? 25. `cfg_select!` 是哪个版本稳定的？`let chains` 与 `if let` guard 的版本和 edition 要求分别是什么？现在最新稳定版和下一个版本是什么？
`cfg_select!` 1.95 稳定，是标准库内置的编译期 `cfg` 分支选择宏，可替代不少 `cfg-if` 用法，支持 `_` 兜底。`let chains` 需要 2024 Edition（1.88 起，`if let ... && ...`）；`match` 分支的 `if let` guard 1.95 稳定（guard 不参与穷尽性检查）。截至核验日 2026-12-19，最新稳定版是 1.100.1（2026-11-27）；1.101.0 计划 2026-12-24 发布，核验日仍是 beta；nightly 为 1.102.0。
???

<!-- group: 模式控制流专题 -->
## 16 · match、if let、? 模式控制流专题 {#patterns}

<span class="version-tag">TRPL 第 6 / 9 / 18 章 · 基础语法 · 全版本稳定</span>

<img src="pic/handbook-match-iflet-question.svg" alt="match、if let、let-else、? 的选型决策图" style="max-width:100%;height:auto;display:block;margin:10px auto">

本节把 [TRPL 第 6 章枚举与模式匹配](https://kaisery.github.io/trpl-zh-cn/ch06-00-enums.html)、[第 9 章错误处理](https://kaisery.github.io/trpl-zh-cn/ch09-00-error-handling.html) 与 [第 18 章模式](https://kaisery.github.io/trpl-zh-cn/ch18-00-patterns.html) 中分散讲解的 **match / if let / let-else / `?`** 集中对照。四者本质是同一套“模式匹配”能力的不同写法：

:::callout note 先记住一条主线
`match` 是完整的模式匹配控制流；`if let` 是它“只关心一种模式”的语法糖；`let-else` 把“不匹配就提前返回”变成一行；`?` 则把 `Result`/`Option` 的“成功解包、失败提前返回”模板化。原文对 `if let` 的定位是：“可以认为 `if let` 是 `match` 的一个语法糖，它当值匹配某一模式时执行代码而忽略所有其他值。”
:::

### 16.1 match：完整的模式匹配控制流

对应原文：[match 控制流结构（示例 6-3 ~ 6-5）](https://kaisery.github.io/trpl-zh-cn/ch06-02-match.html)。

Rust 的 `match` 把一个值与一系列**模式**比较，执行第一个匹配的分支。模式的来源很广：字面值、变量、通配符、解构等（第 18 章全部列出）。原文用“硬币分类器”类比：硬币滑过不同孔径的轨道，掉进第一个合适的孔。

```rust
enum Coin { Penny, Nickel, Dime, Quarter }

fn value_in_cents(coin: Coin) -> u8 {
    match coin {
        Coin::Penny => 1,
        Coin::Nickel => 5,
        Coin::Dime    => 10,
        Coin::Quarter => 25,
    }
}
```

三个必须先建立的认知：

1. **被匹配表达式可以是任意类型**。`if` 要求条件是 `bool`；`match` 的被匹配值可以是枚举、数字、`Option`、`Result`、结构体……任何类型。
2. **match 是表达式**。每个分支关联的代码是一个表达式，其结果就是整个 `match` 的返回值；分支代码多行时用 `{}`，块尾表达式作为该分支的值，块后逗号可省略。
3. **分支按顺序匹配**，第一个匹配的分支执行后不再比较后续分支——所以通配分支必须放最后，否则后面的分支永远匹配不到（编译器会警告 unreachable pattern）。

#### 绑定值的模式：从枚举变体里取出数据

```rust
#[derive(Debug)]
enum UsState { Alabama, Alaska }
enum Coin { Penny, Nickel, Dime, Quarter(UsState) }

fn value_in_cents(coin: Coin) -> u8 {
    match coin {
        Coin::Penny   => 1,
        Coin::Nickel  => 5,
        Coin::Dime    => 10,
        Coin::Quarter(state) => {          // state 绑定到变体内部的值
            println!("State quarter from {state:?}!");
            25
        }
    }
}
```

这是 Rust 代码里最常见的形态：**match 一个枚举 → 把内部值绑定到变量 → 按值处理**。

#### 匹配 `Option<T>`：把“空”变成显式分支

```rust
fn plus_one(x: Option<i32>) -> Option<i32> {
    match x {
        None    => None,
        Some(i) => Some(i + 1),   // i 绑定 Some 里的值
    }
}
```

#### 穷尽性：编译期挡住“忘了处理 None”

原文强调 `match` 必须是**穷尽的（exhaustive）**。漏掉 `None` 时：

```rust
fn plus_one_bad(x: Option<i32>) -> Option<i32> {
    match x {
        Some(i) => Some(i + 1),
    }
}
// error[E0004]: non-exhaustive patterns: `None` not covered
```

Rust 不只报“没覆盖”，还能指出**具体漏了哪个模式**。原文的评价是：这让我们“免于假设拥有一个实际上为空的值，从而使那个价值亿万的错误（null）不可能发生”。

#### 通配模式 `other`、`_` 与 `()`

```rust
let dice_roll = 9;
match dice_roll {
    3 => add_fancy_hat(),
    7 => remove_fancy_hat(),
    other => move_player(other),   // 捕获其余值并使用
}
```

```rust
match dice_roll {
    3 => add_fancy_hat(),
    7 => remove_fancy_hat(),
    _ => reroll(),                 // 匹配任意值但不绑定
}
```

```rust
match dice_roll {
    3 => add_fancy_hat(),
    7 => remove_fancy_hat(),
    _ => (),                       // 单元值：其余情况什么都不做
}
```

| 兜底写法 | 含义 | 何时用 |
| --- | --- | --- |
| `other => f(other)` | 匹配并**绑定**其余值 | 需要用到那个值（如 `move_player(other)`） |
| `_ => f()` | 匹配但**不绑定** | 其余值用不上，但要执行动作（如 `reroll()`） |
| `_ => ()` | 匹配且什么都不做 | 明确表示其余情况忽略 |

:::callout warn `_` 与 `_name` 不同：`_` 不绑定、`_name` 会移动所有权
[第 18 章原文示例](https://kaisery.github.io/trpl-zh-cn/ch18-03-pattern-syntax.html)里，`if let Some(_s) = s` 会把 `String` 移动进 `_s`，之后再 `println!("{s:?}")` 报 E0382；改成 `if let Some(_) = s` 则不绑定、`s` 仍可用。`_` 是真正的“不拿走”，`_s` 只是“不警告但未使用”。
:::

### 16.2 从 match 改进为 if let：省掉样板代码

对应原文：[if let 和 let else 简洁控制流（示例 6-6 ~ 6-9）](https://kaisery.github.io/trpl-zh-cn/ch06-03-if-let.html)。

场景：只关心一个模式，其余情况什么都不做。用 `match` 得给穷尽性补一个 `_ => ()`：

```rust
// 冗长版：为了穷尽性补上 _ => ()
let config_max = Some(3u8);
match config_max {
    Some(max) => println!("The maximum is configured to be {max}"),
    _ => (),
}

// 简洁版：if let 等价于上面
if let Some(max) = config_max {
    println!("The maximum is configured to be {max}");
}
```

`if let` 后面是“一个模式 + 一个表达式”，工作方式与 `match` 相同：表达式对应被匹配值，模式对应第一个分支。原文明确权衡：**更少输入、更少缩进、更少样板，但失去穷尽性检查**——编译器不再提醒你漏掉了其他变体。

#### if let 带 else：把 `_` 分支写成 else 块

```rust
// match 版
let mut count = 0;
match coin {
    Coin::Quarter(state) => println!("State quarter from {state:?}!"),
    _ => count += 1,
}

// if let + else 版：行为相同
let mut count = 0;
if let Coin::Quarter(state) = coin {
    println!("State quarter from {state:?}!");
} else {
    count += 1;
}
```

#### 嵌套 if let 的问题：两条控制流缠绕

原文示例 6-7 在 `if let Coin::Quarter(state)` 里再嵌套一层 `if state.existed_in(1900)`，返回 `Some(...)`，`else` 返回 `None`。原文评价：“如果完成的工作更为复杂，则可能难以追踪顶层分支是如何关联的。”

#### let-else：让主流程保持在“愉快路径”

先把 `if let` 改写成“产生一个值或提前返回”（示例 6-8）：

```rust
let state = if let Coin::Quarter(state) = coin {
    state
} else {
    return None;
};
```

再用 `let-else` 一行表达（示例 6-9）：

```rust
let Coin::Quarter(state) = coin else {
    return None;
};
// 从这里开始 state 已在作用域内，主流程继续向下
```

规则：模式匹配成功 → 把绑定值交给**外层作用域**；不匹配 → 执行 `else` 块，它必须**从函数返回**（或发散）。原文说这能“让函数主体沿着愉快路径继续向下，而不必像 `if let` 那样让两个分支具有明显不同的控制流”。

| 写法 | 匹配成功 | 不匹配 | 穷尽性 | 适用 |
| --- | --- | --- | --- | --- |
| `match` | 执行对应分支 | 执行其他分支 | **强制** | 多个分支、要覆盖全部情况 |
| `if let` | 执行 if 块 | 忽略或走 `else` | 无 | 只关心一个模式 |
| `let-else` | 绑定值到外层 | **必须提前返回** | 无（但失败即退出） | 提前取内部值，主流程不缩进 |

:::callout tip 选择建议（原文原意）
“当枚举值包含数据时，你可以根据需要处理多少情况来选择使用 `match` 或 `if let`。”需要覆盖所有变体 → `match`；只关心一种且其余无所谓 → `if let`；其余情况属于“不该走到这里” → `let-else` 提前返回。
:::

### 16.3 `?` 运算符：把错误传播模板化

对应原文：[用 Result 处理可恢复的错误（示例 9-6 ~ 9-12）](https://kaisery.github.io/trpl-zh-cn/ch09-02-recoverable-errors-with-result.html)。

#### 一个函数的四个演进版本（原文的 read_username_from_file）

**版本 1：纯 `match` 手动传播**——`Ok` 取值，`Err` 用 `return Err(e)` 提前返回：

```rust
use std::fs::File;
use std::io::{self, Read};

fn read_username_from_file() -> Result<String, io::Error> {
    let username_file_result = File::open("hello.txt");
    let mut username_file = match username_file_result {
        Ok(file) => file,
        Err(e) => return Err(e),          // 提前返回错误
    };
    let mut username = String::new();
    match username_file.read_to_string(&mut username) {
        Ok(_) => Ok(username),
        Err(e) => Err(e),                 // 函数最后一个表达式
    }
}
```

**版本 2：用 `?`**——原文定义：“如果 `Result` 的值是 `Ok`，这个表达式就会返回 `Ok` 中的值，程序继续执行；如果值是 `Err`，`Err` 就会像使用了 `return` 关键字一样，作为整个函数的返回值提前返回。”

```rust
fn read_username_from_file() -> Result<String, io::Error> {
    let mut username_file = File::open("hello.txt")?;   // Ok 解包 / Err 返回
    let mut username = String::new();
    username_file.read_to_string(&mut username)?;
    Ok(username)
}
```

**版本 3：`?` 之后链式调用**——省掉中间变量：

```rust
fn read_username_from_file() -> Result<String, io::Error> {
    let mut username = String::new();
    File::open("hello.txt")?.read_to_string(&mut username)?;
    Ok(username)
}
```

**版本 4：直接用标准库封装**——原文说这样“没有展示错误处理的机会”，但工程中最简洁：

```rust
fn read_username_from_file() -> Result<String, io::Error> {
    fs::read_to_string("hello.txt")
}
```

#### `?` 与 `From`：自动转换错误类型

这是 `?` 相比手写 `match` 的**额外能力**。原文：被 `?` 作用的错误值会经过 `From::from`，“接收到的错误类型会被转换成当前函数返回类型里定义的错误类型”。于是函数内部多种错误来源可以用**一个统一的错误枚举**表示，无需手写转换代码：

```rust
#[derive(Debug)]
enum ConfigError { Io(std::io::Error), Parse(std::num::ParseIntError) }

impl From<std::io::Error> for ConfigError {
    fn from(e: std::io::Error) -> Self { Self::Io(e) }
}
impl From<std::num::ParseIntError> for ConfigError {
    fn from(e: std::num::ParseIntError) -> Self { Self::Parse(e) }
}

fn port_from(path: &str) -> Result<u16, ConfigError> {
    let text = std::fs::read_to_string(path)?;   // io::Error 自动转 ConfigError
    let n: u32 = text.trim().parse()?;           // ParseIntError 自动转 ConfigError
    Ok(n as u16)
}
```

#### `?` 也能用于 `Option`，但不能混用

```rust
fn last_char_of_first_line(text: &str) -> Option<char> {
    text.lines().next()?.chars().last()   // next() 为 None 则提前返回 None
}
```

规则（原文）：

- `?` 只能用于**返回类型兼容**的函数：返回 `Result` 的函数里对 `Result` 用，返回 `Option` 的函数里对 `Option` 用；
- **不能混搭**：`?` 不会自动把 `Result` 转成 `Option` 或反之；需要时用 `Result::ok()` / `Option::ok_or()` 显式转换；
- 在返回 `()` 的 `main` 里用 `?` 报错 E0277：`the ? operator can only be used in a function that returns Result or Option (or another type that implements FromResidual)`。

修复方式之一是让 `main` 返回 `Result<(), Box<dyn Error>>`：

```rust
use std::error::Error;
use std::fs::File;

fn main() -> Result<(), Box<dyn Error>> {
    let greeting_file = File::open("hello.txt")?;
    Ok(())
}
```

`Box<dyn Error>` 是“任何类型的错误”的 trait 对象，因此多种错误来源的 `?` 都能通过。原文还提到：`main` 返回 `Ok(())` 以 0 退出，返回 `Err` 以非零退出；也可返回任何实现 `Termination` 的类型（如 `ExitCode`）。

:::callout warn `?` 与 `match` 的关键差别不要忘
`?` 展开后等价于 match 的“成功解包 / 失败提前返回”，但多了一步 `From::from` 类型转换。所以写自定义错误类型时，记得为每种内部错误实现 `From`，否则 `?` 会报“无法转换”而不是“无法传播”。
:::

### 16.4 模式语法速查：match / if let 的“模式”到底是什么

对应原文：[模式语法（第 18.3 节）](https://kaisery.github.io/trpl-zh-cn/ch18-03-pattern-syntax.html)。下表是 `match` 分支与 `if let` 左侧可以写的全部常见形态。

| 语法 | 写法示例 | 含义 |
| --- | --- | --- |
| 字面量 | `1 => ...` | 匹配具体值 |
| 变量 | `Some(y) => ...` | 匹配任意值并绑定；会遮蔽外层同名变量 |
| 通配符 | `_ => ...` | 匹配任意值但不绑定、不移动所有权 |
| 或模式 | `1 \| 2 => ...` | 匹配任一模式 |
| 范围 | `1..=5 => ...`、`'a'..='j' => ...` | 闭区间，数字与 char 可用 |
| 解构结构体 | `let Point { x, y } = p;` | 按字段绑定；`{ x: 0, y }` 可同时测字面值并绑定 |
| 解构枚举 | `Message::ChangeColor(r, g, b) => ...` | 变体携带的数据逐一绑定 |
| 嵌套解构 | `Message::ChangeColor(Color::Hsv(h,s,v)) => ...` | 多层枚举/结构体一起拆 |
| 忽略部分值 | `(first, _, third, _, fifth) => ...` | 只取需要的元素 |
| 忽略剩余 | `Point { x, .. }`、`(first, .., last)` | `..` 忽略未列出的部分；一个元组模式里只能用一次 |
| 匹配守卫 | `Some(x) if x % 2 == 0 => ...` | 模式 + 额外条件都成立才匹配；**只能用于 match，不能用于 if let / while let** |
| `@` 绑定 | `id @ 3..=7 => ...` | 测范围的同时把原值绑定到变量 |

:::callout warn 两个易踩点
- **匹配守卫只属于 `match`**：`if let` / `while let` 不能写 `if` 守卫；守卫作用于整个 `|` 模式（`4 | 5 | 6 if y` 等价于 `(4 | 5 | 6) if y`，不是只作用于 `6`）。
- **`..` 必须无歧义**：`(.., second, ..)` 编译报错 ``..` can only be used once per tuple pattern`。
:::

### 16.5 三种写法的逐项对比（一看就懂）

同一个“取配置端口”需求，三种写法并列：

```rust
// A. match：穷尽、分支完整
fn port_match(x: Option<i32>) -> Option<i32> {
    match x {
        Some(p) if (0..=65535).contains(&p) => Some(p),
        Some(_) => None,   // 超范围
        None    => None,   // 没配置
    }
}

// B. if let：只关心有值的分支
fn port_iflet(x: Option<i32>) -> Option<i32> {
    if let Some(p) = x {
        if (0..=65535).contains(&p) { return Some(p); }
    }
    None
}

// C. let-else：先取出值，主流程愉快路径
fn port_let_else(x: Option<i32>) -> Option<i32> {
    let Some(p) = x else { return None; };
    (0..=65535).contains(&p).then_some(p)
}

// D. ?：在返回 Option 的函数里传播“没有值”
fn port_question(x: Option<i32>) -> Option<i32> {
    let p = x?;            // None 直接返回 None
    (0..=65535).contains(&p).then_some(p)
}
```

| 维度 | `match` | `if let` | `let-else` | `?` |
| --- | --- | --- | --- | --- |
| 本质 | 完整模式匹配 | `match` 的语法糖 | 不匹配即早退 | `Result`/`Option` 传播模板 |
| 覆盖情况数 | 任意多，强制穷尽 | 通常 1 种（可加 else） | 1 种 | 成功/失败 2 种 |
| 漏掉情况时 | **编译报错 E0004** | 静默忽略 | 必须返回（静默退出） | 由函数返回类型决定 |
| 绑定值作用域 | 分支块内 | if 块内 | **外层作用域** | 当前函数后续 |
| 会做 `From` 转换 | 否 | 否 | 否 | **是** |
| 典型场景 | 枚举全分支、`Option` 双分支 | 只处理一种变体、计数 | 取内部值后继续主流程 | 错误/空值逐层上抛 |

### 16.6 原文链接与配套代码

| 主题 | TRPL 中文版链接 | 对应示例 |
| --- | --- | --- |
| match 控制流 | [ch06-02-match](https://kaisery.github.io/trpl-zh-cn/ch06-02-match.html) | 示例 6-3 ~ 6-5：硬币分类、绑定值、匹配 Option、穷尽性、通配 |
| if let / let-else | [ch06-03-if-let](https://kaisery.github.io/trpl-zh-cn/ch06-03-if-let.html) | 示例 6-6 ~ 6-9：省略 `_ => ()`、else、愉快路径 |
| Result 与 `?` | [ch09-02-recoverable-errors-with-result](https://kaisery.github.io/trpl-zh-cn/ch09-02-recoverable-errors-with-result.html) | 示例 9-6 ~ 9-12：match 传播 → `?` → 链式 → main 返回 Result |
| 模式语法全集 | [ch18-03-pattern-syntax](https://kaisery.github.io/trpl-zh-cn/ch18-03-pattern-syntax.html) | 字面量、`|`、`..=`、解构、`..`、守卫、`@` |
| 模式出现的位置 | [ch18-01-all-the-places-for-patterns](https://kaisery.github.io/trpl-zh-cn/ch18-01-all-the-places-for-patterns.html) | match、if let、while let、for、let、函数参数 |
| 穷尽性与可反驳性 | [ch18-02-refutability](https://kaisery.github.io/trpl-zh-cn/ch18-02-refutability.html) | 可反驳 / 不可反驳模式 |

可运行代码见重学工程 `D:/code/workspace/rust-relearn`：

```bash
cargo run --bin tour -- 06      # 枚举与模式：match / 守卫 / @ / 或模式
cargo run --bin tour -- 09      # 错误处理：? 传播与错误链
cargo test --doc                # 含 compile_fail 示例，验证穷尽性等报错
```


<!-- group: 附录 -->
## 15 · 资料、核验说明与更新方法 {#sources}

### 15.1 本手册依据的官方入口

| 主题 | 入口 |
| --- | --- |
| 各版本发布公告 | [Rust Blog](https://blog.rust-lang.org/) 与 [Rust Releases 目录](https://blog.rust-lang.org/releases/) |
| 逐版本细节与兼容性说明 | [Rust Release Notes](https://doc.rust-lang.org/stable/releases.html)（可切换到各版本，如 `/1.100.1/`） |
| 2024 Edition 全部变化 | [The Rust Edition Guide: Rust 2024](https://doc.rust-lang.org/edition-guide/rust-2024/index.html) |
| Cargo lint 与配置 | [Cargo Lints](https://doc.rust-lang.org/cargo/reference/lints.html)、[Cargo Config: build.warnings](https://doc.rust-lang.org/cargo/reference/config.html#buildwarnings) |
| 标准库 API | [std docs](https://doc.rust-lang.org/std/)（`DropGuard`、`Allocator`、`cfg_select!`、`NumBuffer`、`MaybeUninit`、`Pin` 等） |
| 版本日历与 beta/nightly 计划 | [releases.rs](https://releases.rs/) |
| 基础教材（你学过的） | [The Rust Programming Language 中文版](https://kaisery.github.io/trpl-zh-cn/)、[The Rustonomicon 中文版](https://nomicon.purewhite.io/) |
| 英文进阶 | [The Rustonomicon](https://doc.rust-lang.org/nomicon/)、[The Rust Reference](https://doc.rust-lang.org/reference/)、[The Unstable Book](https://doc.rust-lang.org/unstable-book/) |

### 15.2 核验说明

- **时间点**：所有版本号、发布日期与“稳定/未稳定”判断核验于 **2026-12-19**。当时 stable = 1.100.1（2026-11-27），beta = 1.101.0（计划 2026-12-24 稳定），nightly = 1.102.0。1.101 的内容仍可能变化，发布前不要写进依赖基线。
- **验证方式**：本手册中不依赖 1.95+ 新 API 的若干完整示例（所有权、`RefCell`、`LazyLock`、`get_disjoint_mut`、`array_windows`、async 闭包、`Pin` 递归 future、`MaybeUninit`、2024 RPIT 行为、C 字符串 FFI 声明等）已在本机 `rustc 1.94.0`（edition 2024）上编译并通过运行时断言。标注 **1.95+ / 1.98+ / 1.99+ / 1.100+** 的 API 依据官方发布说明与标准库文档整理，截至核验日**尚未**在本机 1.94 工具链上编译；升级到 1.100.1 后建议用 `cargo test` 或小示例验证。
- **已知限制**：`tokio`、`thiserror`、`anyhow`、`trait_variant`、`async-trait`、`criterion`、`rayon` 等第三方 crate 的示例仅用于说明惯用法，未锁定具体版本；使用前按 `cargo add` 后的版本文档为准。第三方 crate 不在 Rust 发布说明的稳定性承诺内。
- **易变事实**：工具链最新版本、目标平台 tier、Cargo 行为与标准库稳定项都会随每 6 周一次的发布更新。写长期项目时，把“最新版本”落到项目的 `rust-toolchain.toml` / `rust-version` / CI 矩阵中，而不是写死在文档里。

### 15.3 以后怎么保持不生疏

1. **每个发布周期看一次发布公告**：读 “What's in 1.xx stable” 与 “Compatibility Notes”，只关注和你项目相关的语言/库/Cargo 条目；其余扫标题即可。
2. **本地固定工具链，按需升级**：`rustup show`、`rust-toolchain.toml`；升级前读公告并跑 `cargo test --workspace --all-features`，不要自动追 nightly（除非需要某个特性且有 CI 兜底）。
3. **写小工具时反刍**：每个小工具刻意用上一两个新学到的惯用法（`let else`、`Cow`、`entry`、`thiserror`+`anyhow`、`thread::scope`/`rayon`、`async` 闭包），比反复读文档有效。
4. **让编译器当助教**：`cargo clippy -- -W clippy::pedantic` 先看再挑；`cargo doc --open` 读标准库 trait 的 “Implementors” 与 “Required Methods” 比背 API 有用；遇到 borrow 报错先画生命周期/所有权图而不是搜“怎么让编译器闭嘴”。
5. **unsafe 代码慢就是快**：每个 `unsafe` 块写 `SAFETY`，加 Miri 测试；`unsafe_op_in_unsafe_fn` 保持 deny；新 unsafe 项目先读 Nomicon 的 “Meet Safe and Unsafe” 与 “Data Layout” 章节再看 “Unchecked Uninitialized Memory” 与 “Exception Safety”。

---

> **最后更新**：2026-12-20 · 基于 Rust 1.100.1 稳定版与 1.101.0 beta 状态 · 新增第 16 节 match / if let / `?` 模式控制流专题 · 供个人复习使用，请以官方文档为最终依据。
