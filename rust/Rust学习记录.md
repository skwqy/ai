# Rust 学习记录

> **文档形式**：Markdown 主文档 + `pic/` 子目录存 SVG 图片。SVG 是矢量文本，放大不失真、可直接编辑，GitHub / RustRover / 常见 Markdown 预览器都能显示；后续问题继续往下追加即可。若是标准流程图，也可以改用 Mermaid 代码块，这里保留 SVG 是为了还原原图的样式。
>
> 图片路径：`pic/borrow-write-lock.svg`（问题 1）、`pic/area-borrow-vs-move.svg`（问题 2）、`pic/ownership-checklist.svg`（问题 2 补充）、`pic/big-array-value-vs-ref.svg`（问题 2 补充 2）、`pic/char-utf8-compare.svg`（问题 3）、`pic/closure-param-vs-capture.svg`（问题 4）、`pic/enum-message-size.svg`（问题 5）、`pic/async-tx-drop-none.svg`（问题 6）、`pic/java-virtual-thread-vs-rust-async.svg`（问题 7）、`pic/rust-async-vs-java-callback.svg`（问题 8）

## 问题 1：`change(&mut s)` 时，`s` 和 `&mut s` 是不是两个变量都能修改 `s`？

- 记录日期：2026-12-19
- 参考文档：<https://kaisery.github.io/trpl-zh-cn/ch04-02-references-and-borrowing.html>
- 复现环境：`rustc 1.100.1 (20ddd0171 2026-11-25)`，edition 2024

### 问题代码

```rust
fn main() {
    let mut s = String::from("hello");
    change(&mut s);
}

fn change(some_string: &mut String) {
    some_string.push_str(", world");
}
```

### 结论

**不是“两个变量同时都能修改”。** 这里确实有两个绑定（`s` 和 `some_string`），但只有一个 `String` 值。`&mut s` 不是复制出一个可修改的副本，而是把对同一个 `String` 的**独占写入权临时移交**给 `some_string`；调用期间 `s` 被冻结，既不能写也不能读。函数返回后借用结束，`s` 才恢复访问权，所以最终打印 `hello, world`。

### 图：写入权移交时间线

![可变借用的写入权移交时间线](pic/borrow-write-lock.svg)

### 分阶段理解

1. `let mut s = String::from("hello");`：`s` 拥有这个 `String`；`mut` 表示这个绑定可以被修改、可以被可变借用，并不表示此刻存在第二个写入者。
2. `change(&mut s);`：创建可变借用。`some_string` 拥有的是“引用”这个小值，它借到了指向同一个 `String` 的独占写入权。
3. 调用期间：`some_string.push_str(", world")` 修改的仍是同一个 `String`。此时 `main` 里的 `s` 连读都不行，因为读也是一种借用。
4. 返回后：`some_string` 离开作用域，借用结束（精确规则是引用的生命周期到它**最后一次使用**为止，即 NLL），`s` 重新获得完整访问权。

### 实测：违反规则会怎样

原代码编译运行正常，输出：

```text
hello, world
```

若借用未结束就使用 `s`（读也不行）：

```rust
let mut s = String::from("hello");
let r = &mut s;
println!("{s}");        // error[E0502]: 不可变借用与可变借用冲突
r.push_str(", world");
```

若同时创建两个可变借用：

```rust
let mut s = String::from("hello");
let r1 = &mut s;
let r2 = &mut s;        // error[E0499]: 同一时刻不能多次可变借用
r1.push_str("a");
r2.push_str("b");
```

### 对应文档规则

> 在任意给定时间，**要么**只能有一个可变引用，**要么**只能有多个不可变引用。  
> 引用必须始终有效。

目的是在编译期阻止数据竞争。Rust 不在运行时检查借用，所以这份独占性是零运行时成本的。

### 两个易混点

- `let mut s` 里的 `mut` 是**绑定的可变性**；`&mut String` 是**可变借用**。如果 `s` 没写 `mut`，取 `&mut s` 会报 E0596。
- `fn change(some_string: &mut String)` 不需要写成 `mut some_string`。`push_str` 接收 `&mut self`，而 `some_string` 本身已经是 `&mut String`。只有想让这个引用**改指向另一个 `String`** 时，才需要 `mut some_string`。

### 类比

`s` 是房主，`&mut s` 是把唯一一把钥匙临时借给 `change`。借出期间房主不能进屋，也不能再把钥匙借给别人；朋友用完归还，房主才重新获得访问权。这就是“独占可变借用”——编译期检查，运行时没有锁。

---

## 问题 2：`Rectangle` 在栈上，`area` 为什么用 `&Rectangle` 而不是 `Rectangle`？

- 记录日期：2026-12-19
- 参考文档：<https://kaisery.github.io/trpl-zh-cn/ch05-02-example-structs.html>
- 复现环境：`rustc 1.100.1 (20ddd0171 2026-11-25)`，edition 2024

### 问题代码

```rust
struct Rectangle {
    width: u32,
    height: u32,
}

fn main() {
    let rect1 = Rectangle {
        width: 30,
        height: 50,
    };
    println!(
        "The area of the rectangle is {} square pixels.",
        area(&rect1)
    );
}

fn area(rectangle: &Rectangle) -> u32 {
    rectangle.width * rectangle.height
}
```

### 结论

**借用的首要原因是保留所有权，而不是性能。** `area` 只需要读 `width` 和 `height`，不需要拥有 `rect1`；写成 `&Rectangle` 后，`main` 仍是 `rect1` 的所有者，调用结束还能继续使用它。如果写成 `area(rect1)`，由于 `Rectangle` 没有实现 `Copy`，`rect1` 会被**移动**进函数，之后 `main` 再用它就报 E0382。

“在栈上”不改变判断：栈上值的传参同样会发生所有权转移；借用只是把只读访问临时借出去，不发生转移。

### 图：传值与借用的区别

![传值与借用：栈上 Rectangle 的两种传递方式](pic/area-borrow-vs-move.svg)

### 分阶段理解

1. `let rect1 = Rectangle { ... };`：在 `main` 的栈帧里创建实例，`rect1` 是它的所有者。`Rectangle` 未派生 `Copy`，所以赋值或按值传参都会移动它。
2. `area(&rect1);`：创建的是不可变借用。函数拿到一个**指向同一对象**的引用，不是新对象，也没有所有权转移。
3. `rectangle.width`：通过引用访问字段。TRPL 原文特别说明：**访问对结构体的引用的字段不会移动字段的所有权**，因此读结构体字段时经常用引用。
4. 函数返回后借用结束，`main` 仍然拥有 `rect1`，后续代码可以正常访问。

### 实测

按值传参后再使用 `rect1`：

```rust
#[derive(Debug)]
struct Rectangle { width: u32, height: u32 }

fn main() {
    let rect1 = Rectangle { width: 30, height: 50 };
    println!("{}", area(rect1));
    println!("{:?}", rect1);   // 这里会报错
}
fn area(rectangle: Rectangle) -> u32 { rectangle.width * rectangle.height }
```

编译诊断（关键行）：

```text
error[E0382]: borrow of moved value: `rect1`
  --> src/main.rs:6:22
  |
5 |     println!("{}", area(rect1));
  |                         ----- value moved here
6 |     println!("{:?}", rect1);
  |                      ^^^^^ value borrowed here after move
  |
note: consider changing this parameter type in function `area` to borrow instead if owning the value isn't necessary
```

若给 `Rectangle` 加 `#[derive(Clone, Copy)]`，按值传参就合法，调用后 `rect1` 仍可用，但这是“复制了 8 字节”，不是零成本；结构体变大后复制成本随之上升。

大小实测（64 位）：

```text
Rectangle  = 8 bytes
&Rectangle = 8 bytes
```

所以在这个具体例子里，传值和借用的**字节搬运成本几乎一样**；差别主要在所有权语义，而不是性能。

### 对应文档规则

> 我们希望借用结构体而不是获取它的所有权，这样 `main` 函数就可以保持 `rect1` 的所有权并继续使用它，所以这就是为什么在函数签名和调用的地方会有 `&`。
>
> 访问对结构体的引用的字段不会移动字段的所有权，这就是为什么你经常看到对结构体的引用。

### 易混点

- “栈上对象复制很便宜”不等于“应该传值”。Rust 里传值默认意味着**移动**，改变的是所有权归属，这比几个字节更重要。
- `&Rectangle` 不是把栈上的结构体复制到别处，只是一个指向原对象的引用（指针）。你写 `rectangle.width` 而不是 `(*rectangle).width`，是自动解引用在起作用。
- 函数只读 → `&T`；函数要修改 → `&mut T`；函数要消费/转移这个值（比如把它放进另一个集合）→ `T`。

### 类比

把 `Rectangle` 想成一张纸质表格：`area(rect1)` 是把**原件**交给函数，`main` 手里就没了；`area(&rect1)` 是把表格指给函数看一眼，原件仍留在 `main` 手里，看完还能继续用。

### 补充：什么样的对象需要考虑所有权

![是否需要关心所有权的三个判断问题](pic/ownership-checklist.svg)

**先纠正一个说法**：Rust 里**每个值都有且只有一个所有者**，不存在“不需要考虑所有权的对象”。所谓“不用考虑”，只意味着所有权转移对当前代码**没有可观察影响**——要么类型实现了 `Copy`，转移只是复制位模式；要么你主动放弃原值，之后不再用它。

**需要认真考虑所有权的对象 / 场景：**

1. **非 `Copy` 类型**：移动后原绑定立即失效。典型如 `String`、`Vec<T>`、`Box<T>`、`HashMap`、未派生 `Copy` 的自定义 `struct` / `enum`。
2. **拥有堆资源或系统资源的类型**：`String`/`Vec` 拥有堆缓冲区，`File`/`TcpStream`/`MutexGuard`/`JoinHandle` 拥有文件句柄、锁或线程。所有权决定**谁在何时析构/释放**，这比字节数重要得多。
3. **需要跨作用域存活**：要把值放进集合、作为返回值交出、`move` 进线程或闭包、存进结构体长期持有，都必须显式转移所有权。
4. **析构有副作用**：锁守卫、文件锁、连接等，提前 drop 会释放锁或关闭连接，所有权转移会改变副作用发生的时机。
5. **大数组即使 `Copy` 也要留意**：`[T; N]` 在 `T: Copy` 时是 `Copy`，按值传参会复制整块数据（例如 `[u8; 4096]` 复制 4 KiB），此时借用更划算。

**基本不用纠结的场景：**

1. **`Copy` 类型**：整数、浮点、`bool`、`char`、裸指针，以及显式 `#[derive(Copy, Clone)]` 的小结构体。传值后原绑定仍可用。
2. **引用 `&T` / `&mut T`** 本身是 `Copy` 的：把引用传来传去不会“用掉”引用；但被引用对象仍然只有一个所有者。
3. **调用后确实不再需要原值**：这时直接传值是合理的，不必强行借用。
4. **零大小类型**（`()`、`PhantomData<T>`）：没有资源，复制没有成本，所有权判断对代码几乎无影响。

**判断三步（对应上图）：**

1. 类型实现 `Copy` 吗？是 → 传值即可，原绑定仍可用。
2. 否；调用后还要用原值吗？是 → 用 `&T` 借用，所有权留在调用方。
3. 否；要把值转移/长期保存吗？是 → 传值 `T`（移动），原绑定失效；如果只是临时读一下，借用通常更清晰。

**回到问题 2**：根源就在这里——`Rectangle` 只有两个 `u32` 字段，看起来像“天生该 Copy 的小对象”，但 Rust **不会自动为自定义 `struct` 派生 `Copy`**，它默认非 `Copy`。而我们又想在 `area(&rect1)` 之后继续用 `rect1`，所以必须借用。如果加上 `#[derive(Clone, Copy)]`，按值传参就合法，所有权转移变得无感——这正是“需要考虑”与“不需要考虑”的分界线。

### 补充 2：传值拷贝、传引用不拷贝，和 C++ 引用是一个概念吗？

![大数组传值与传引用的拷贝代价](pic/big-array-value-vs-ref.svg)

**结论**：你对拷贝代价的理解是对的；但 Rust 的 `&T` 和 C++ 的 `T&` **形似而神不似**——目的相同（避免拷贝、别名访问已有对象），约束完全不同。

**实测数据（64 位，rustc 1.100.1）：**

```text
[u8; 4096]  = 4096 bytes
&[u8; 4096] = 8 bytes
let b = a; 之后 a[0] 仍可读  →  数组确实是 Copy
```

**为什么传引用省拷贝**

- 传值：把整个 4096 字节的值放进被调函数的新栈帧，形成一个**独立副本**；被调函数改它不会影响调用方。
- 传引用：只复制一个 8 字节指针，指向**原来那个**数组，没有数据副本。
- 但要区分**语义**和**实际机器码**：优化器在 `-O2` 且函数内联时，可能把按值传参的拷贝优化掉。所以“省 4 KiB”是 API 层面确定的语义差异，不一定等于运行时真的少了 4 KiB 内存写入——要下性能结论必须测量。

**栈上对象可以被引用吗？可以，而且最常见**

`&rect1`、`&[u8; 4096]` 引用的都是栈上的局部变量。引用只是一个地址，不在乎对象在栈、堆还是静态区。Rust 绝大多数借用都发生在栈上。

唯一约束是**生命周期**：引用不能比被引用对象活得更久。实测：

```rust
fn bad() -> &[u8; 4096] {   // error[E0106]: missing lifetime specifier
    let a = [0u8; 4096];
    &a
}

fn bad2() -> &'static [u8; 4096] { // error[E0515]: cannot return reference to local variable
    let a = [0u8; 4096];
    &a
}
```

这就是 C++ 最容易踩坑、而 Rust 在编译期就挡住的地方。

**Rust `&T` 与 C++ `T&` 对比**

| 维度 | Rust `&T` / `&mut T` | C++ `T&` / `const T&` |
|------|----------------------|------------------------|
| 目的 | 避免拷贝、别名访问 | 相同 |
| 本质 | 一个**有大小的值**（指针），`size_of::<&T>() == usize`，可存进结构体、可返回 | 不是对象，只是别名；`sizeof(T&)` 等于 `sizeof(T)`，不能重新绑定，不能直接放容器 |
| 所有权 | 不拥有；所有权另有其主，借用检查保证 | 不拥有；语言不跟踪所有权，靠 RAII 和程序员约定 |
| 别名 | 多个 `&T` 可以；`&mut T` 与其他别名互斥，**编译期拒绝** | 可自由别名，编译器不阻止；数据竞争/UB 靠程序员避免 |
| 生命周期 | 编译器保证不会悬垂 | 可以轻易悬垂（如返回局部引用） |
| 不可变 | `&T` 是深层只读；要内部可变必须显式用 `Cell`/`RefCell`/锁 | `const T&` 是浅层 const，可被 `mutable` 成员或 `const_cast` 打破 |
| 默认传参 | 默认**移动**；`Copy` 类型才复制 | 默认**拷贝**，要 `std::move` 才移动 |

**一句话总结**：都是“借用而不是复制”，但 Rust 把借用的别名规则、生命周期和只读性都编码进类型系统并在编译期检查；C++ 引用更像是给现有对象起了个别名，自由度更高，代价是这些约束要程序员自己维护。

---

## 问题 3：`char` 只能表示 ASCII 吗？底层是 UTF-8 吗？为什么还能直接比较大小？

- 记录日期：2026-12-20
- 参考文档：<https://kaisery.github.io/trpl-zh-cn/ch10-01-syntax.html>（示例 10-4 / 10-5）、[Rust 标准库 `char` 文档](https://doc.rust-lang.org/std/primitive.char.html)、[`str` 文档](https://doc.rust-lang.org/std/primitive.str.html)
- 复现环境：`rustc 1.100.1 (20ddd0171 2026-11-25)`，edition 2024

### 问题代码

```rust
fn largest_char(list: &[char]) -> &char {
    let mut largest = &list[0];
    for item in list {
        if item > largest {
            largest = item;
        }
    }
    largest
}

fn main() {
    let char_list = vec!['y', 'm', 'a', 'q'];
    let result = largest_char(&char_list);
    println!("The largest char is {result}");
}
```

### 结论

1. **`char` 不只是 ASCII**：它是 Unicode **标量值**（Unicode scalar value），能表示 `'中'`、`'é'`、`'😀'` 等非 ASCII 字符。ASCII 只是它的一小部分（`U+0000..=U+007F`）。
2. **`char` 本身不是 UTF-8 编码**：它在内存里**永远占 4 字节**，布局与 ABI 和 `u32` 相同。UTF-8 是 `str` / `String` 的编码方式；同一个字符放进字符串才占 1～4 字节。
3. **可以直接比较**：`item > largest` 比较的是 `char` 的**码点数值**（等价 `u32` 大小），不是 UTF-8 字节长度。因此即使某字符在 UTF-8 里占 3 字节、另一个占 1 字节，也照样能比较。
4. 这能编译，是因为标准库为 `char` 实现了 `PartialOrd` / `Ord` 和 `Copy`。TRPL 这一节的原话是：“标准库已经为 `i32` 和 `char` 实现了 `PartialOrd`。”泛型版 `largest<T>` 则必须加上 `T: PartialOrd + Copy` 才能编译。

### 图：定长码点 vs 变长 UTF-8

![char 的定长表示与比较规则](pic/char-utf8-compare.svg)

### 分阶段理解

1. **取值范围**：`char` 是 `0..=0x10FFFF` 中的 Unicode 标量值，但排除 UTF-16 的代理区 `0xD800..=0xDFFF`。所以 `'中'`（`U+4E2D`）、`'😀'`（`U+1F600`）都是合法的 `char` 字面量；`'A'` 只是 `U+0041`。
2. **内存表示**：`size_of::<char>() = 4`。标准库原文：“`char` is always four bytes in size. This is a different representation than a given character would have as part of a `String`.” 以及 “`char` is guaranteed to have the same size, alignment, and function call ABI as `u32` on all platforms.”
3. **UTF-8 出现在哪里**：`String` / `&str` 内部是 UTF-8 字节序列。`c.len_utf8()` 说的是“把这个 `char` 编码进字符串时占几个字节”，不是 `char` 自己占几个字节。
4. **比较语义**：`item > largest` 两边是 `&char`，`PartialOrd for &char` 最终落到 `char` 自身的顺序实现，按码点数值比较。UTF-8 字节长度的差是编码后的属性，与 `char` 的比较无关。顺带一提，UTF-8 的**字节字典序**恰好与码点序一致，但那不是 `char` 比较的实现依据。
5. **泛型视角**：TRPL 示例 10-5 的 `fn largest<T>(list: &[T]) -> &T` 报 E0369，因为不是所有 `T` 都能用 `>`；加 `T: PartialOrd` 后可以比较，但 `largest = item` 还会把 `*item` 移动出来，所以最终签名还要 `Copy`。`char` 两个 trait 都满足。

### 实测

探针（`rustc --edition 2024`，完整代码在 `D:/tmp/rust_probe/char_facts.rs`）：

```rust
use std::mem::size_of;

fn largest_char(list: &[char]) -> &char {
    let mut largest = &list[0];
    for item in list {
        if item > largest { largest = item; }
    }
    largest
}

fn main() {
    println!("size_of::<char>() = {}", size_of::<char>());
    let chars = ['A', 'é', '中', '😀'];
    println!("size_of_val(&chars) = {}", size_of_val(&chars));
    for c in chars {
        let mut buf = [0u8; 4];
        let utf8 = c.encode_utf8(&mut buf);
        println!("{:?}: U+{:04X}, len_utf8={}, utf8={:02X?}",
                 c, c as u32, c.len_utf8(), utf8.as_bytes());
    }
    let s = "Aé中😀";
    println!("str bytes = {}, chars = {}", s.len(), s.chars().count());
    println!("largest = {:?}", largest_char(&chars));
    println!("'A' < '中' = {}, 'é' < '中' = {}, '中' < '😀' = {}",
             'A' < '中', 'é' < '中', '中' < '😀');
    println!("char::from_u32(0xD800) = {:?}", char::from_u32(0xD800));
}
```

输出：

```text
size_of::<char>()  = 4
size_of::<&char>() = 8
size_of_val(&chars) = 16
'A': U+0041, as u32=65, len_utf8=1, utf8=[41]
'é': U+00E9, as u32=233, len_utf8=2, utf8=[C3, A9]
'中': U+4E2D, as u32=20013, len_utf8=3, utf8=[E4, B8, AD]
'😀': U+1F600, as u32=128512, len_utf8=4, utf8=[F0, 9F, 98, 80]
str bytes = 10, chars = 4
largest_char = '😀'
'A' < '中'   = true
'é' < '中'   = true
'中' < '😀'  = true
sorted = ['A', 'é', '中', '😀']
char::from_u32(0xD800) = None
char::from_u32(0x4E2D) = Some('中')
```

补充探针（组合字符与字符串字典序）：

```text
"é".chars().count()        = 1
"e\u{301}".chars().count() = 2
"é" < "中" (str 字典序)   = true
sorted &str = ["A", "é", "中", "😀"]
```

### 对应文档规则

> `char` is a 'Unicode scalar value' ... （不是笼统的“字符”概念）。  
> `char` is always four bytes in size. This is a different representation than a given character would have as part of a `String`.  
> `char` is guaranteed to have the same size, alignment, and function call ABI as `u32` on all platforms.  
> —— Rust 标准库 `char` 原始类型文档

TRPL 第 10.1 节对泛型报错的解释：

> 这个错误说明 `largest` 的函数体并不能适用于 `T` 所有可能的类型。因为我们想在函数体中比较 `T` 类型的值，所以只能使用那些值可以排序的类型。  
> ……标准库已经为 `i32` 和 `char` 实现了 `PartialOrd`。

### 易混点

- **`char` ≠ 用户眼中的“一个字符”**：`'é'`（预组合，1 个码点）能装进 `char`；`"e\u{301}"`（`e` + 组合重音符，2 个码点）不能。 emoji 家族、带 ZWJ 的序列也往往由多个码点组成，必须按 `&str` 处理，不能塞进一个 `char`。
- **`&[char]` 与 `&str` 的存储不同**：上面 4 个字符，`&[char]` 占 16 字节，`"Aé中😀"` 的 UTF-8 只占 10 字节。`list[0]` 是 O(1) 索引；字符串不能写 `s[0]`，因为 UTF-8 不能按字节随机索引，要用 `s.chars().nth(0)`。
- **比较不是按字节长度**：`'é'`（2 字节）< `'中'`（3 字节）成立，但原因是 `U+00E9 < U+4E2D`；若两个字符 UTF-8 长度相同（如 `'a'` 与 `'b'` 都是 1 字节），比较仍按码点值。
- **代理区不是合法 `char`**：实测 `char::from_u32(0xD800) = None`，`'\u{D800}'` 字面量直接编译失败；`char::from_u32_unchecked` 传入非法值是 UB。
- **教学代码与生产代码**：`largest_char` 用 `list[0]`，空切片会 panic；实际项目应写 `list.iter().max()`，得到 `Option<&char>`，把“空”显式表达出来。

### 类比

把 `char` 想成一张**固定 4 字节的编号牌**，上面写的是 Unicode 码点编号；`String` 则是按编号牌内容打包的**变长信封**（UTF-8，1～4 字节）。`largest_char` 比的是编号牌上的数字大小，不是信封的尺寸——所以即便两个字符的信封长短不同，也能直接比较。

---

## 问题 4：`sort_by_key(|r| r.width)` 里的 `r` 是捕获的吗？闭包的参数和捕获有什么区别？

- 记录日期：2026-12-20
- 参考文档：<https://kaisery.github.io/trpl-zh-cn/ch13-01-closures.html>（示例 13-1 / 13-4 / 13-5 / 13-7 / 13-8 / 13-9）、[`sort_by_key` 文档](https://doc.rust-lang.org/std/primitive.slice.html#method.sort_by_key)
- 复现环境：`rustc 1.100.1 (20ddd0171 2026-11-25)`，edition 2024

### 问题代码

```rust
#[derive(Debug)]
struct Rectangle {
    width: u32,
    height: u32,
}

fn main() {
    let mut list = [
        Rectangle { width: 10, height: 1 },
        Rectangle { width: 3, height: 5 },
        Rectangle { width: 7, height: 12 },
    ];

    list.sort_by_key(|r| r.width);
    println!("{list:#?}");
}
```

TRPL 原文说：`sort_by_key` 接收 `FnMut` 闭包是因为它会多次调用；闭包 `|r| r.width` **不捕获、修改或将任何东西移出它的环境**，所以满足 trait 约束。这里“不捕获”是不是指 `r` 是作为参数传入的、并不是捕获的？

### 结论

**是的，你的理解正确。** 原文里的“环境”（environment）特指**闭包定义时所在的词法作用域**——也就是 `main` 中的 `list` 这类局部变量，而**不是**调用方传进来的东西。

- `r` 写在竖杠里 `|r|`，是闭包的**参数**：由 `sort_by_key` 在每次调用闭包时传入，类型是 `&Rectangle`。
- **捕获**（capture）指的是闭包体引用了定义处作用域里的**自由变量**（既不是参数、也不是闭包体内声明的局部变量），编译器把这些变量打包进闭包对象。
- `|r| r.width` 的闭包体里只出现了参数 `r` 和它的字段 `width`，没有引用 `main` 中任何局部变量，所以是**零捕获**。它不修改、也不消费任何外部值，因此实现了最强的 `Fn`，自然也满足 `FnMut` 约束。

一句话判据：

> 闭包体里用到的名字，**不是参数、也不是闭包体内局部声明的**，才是捕获。

### 图：参数从调用处流入，捕获从定义处流入

![闭包参数与捕获的区别](pic/closure-param-vs-capture.svg)

### 参数与捕获的详细对比

| 维度 | 参数 `r` | 捕获的变量（如 `threshold` / `count`） |
|------|----------|----------------------------------------|
| 来源 | 调用方（`sort_by_key`）在**调用闭包时**传入 | 闭包**定义时**所在作用域里的局部变量 |
| 谁决定 | API 签名决定：这里是 `FnMut(&T) -> K`，所以 `r: &Rectangle` | 闭包体用了哪些自由变量，由编译器推断 |
| 绑定时机 | 每次调用都新建一个参数绑定 | 闭包创建时就决定捕获方式（借用 / 可变借用 / 移动） |
| 在闭包体中的身份 | 已是**已绑定的局部名字**，直接用 | 原本是自由变量，被编译器改写成闭包对象的字段或引用 |
| 对 `Fn` trait 的影响 | **不影响** | **决定**闭包实现 `Fn` / `FnMut` / `FnOnce` 中的哪些 |
| 生命周期 | 由调用者传入的引用决定 | 借用不能长过被借用的值；`move` 可改成按值捕获 |
| 典型写法 | 写在竖杠内的名字，如 `r` | 竖杠外被引用的自由变量，如 `self`、`count`、`threshold` |

### 分阶段理解

1. **编译期扫描闭包体**：编译器找出所有自由变量。`|r| r.width` 中 `r` 是参数，`width` 是字段访问，没有自由变量 → 闭包对象不持有任何外部数据 → 零捕获。
2. **零捕获 ⇒ `Fn`**：TRPL 明确说，`Fn` 适用于“既不会将捕获的值移出闭包自身也不会修改捕获的值的闭包，**以及不从环境中捕获任何值的闭包**”。而 trait 是渐进的：`Fn: FnMut: FnOnce`，所以 `Fn` 闭包一定能当作 `FnMut` 使用。
3. **运行期调用**：`sort_by_key` 对 slice 中每个元素调用闭包一次，把 `&Rectangle` 作为 `r` 传入。`r.width` 是 `u32`（`Copy`），按值复制返回给排序逻辑；这里没有发生字段所有权移动（呼应问题 2：通过引用访问字段不会移动字段）。
4. **为什么原文强调这句**：`FnMut` 约束要求闭包**可以被多次调用**。如果闭包在第一次调用时就把某个捕获值消费掉了（如把 `String` `push` 进 vector），第二次调用就无法重复该操作，这种闭包只实现 `FnOnce`，不能传给 `sort_by_key`。原文是在解释“为什么这个简单闭包能通过约束”，不是在说“`r` 是从环境拿来的”。

### 实测

正例探针（`need_fn` / `need_fn_mut` / `need_fn_once` 分别要求对应 trait，完整代码在 `D:/tmp/rust_probe/closure_capture_ok.rs`）：

```rust
fn need_fn<F: Fn(&Rectangle) -> u32>(_f: F) {}
fn need_fn_mut<F: FnMut(&Rectangle) -> u32>(_f: F) {}
fn need_fn_once<F: FnOnce(&Rectangle) -> u32>(_f: F) {}

// A: 无捕获：只使用参数 r
need_fn(|r: &Rectangle| r.width);
need_fn_mut(|r: &Rectangle| r.width);
need_fn_once(|r: &Rectangle| r.width);

// B: 不可变借用捕获 threshold
let threshold = 5u32;
need_fn(|r: &Rectangle| if r.width > threshold { r.width } else { 0 });

// C: 可变借用捕获 count → 不是 Fn
let mut count = 0u32;
need_fn_mut(|r: &Rectangle| { count += 1; r.width });

// D: move 按值捕获 String，但闭包体只借用打印，不消费 → 仍是 Fn
let tag = String::from("tag");
need_fn(move |r: &Rectangle| { println!("tag = {tag}"); r.width });
```

输出：

```text
A: no capture => Fn + FnMut + FnOnce OK
B: immutable borrow => Fn + FnMut + FnOnce OK
C: mutable borrow => FnMut + FnOnce OK
D: move capture without consuming => still Fn OK
sorted list = [Rectangle { width: 3, ... }, Rectangle { width: 7, ... }, Rectangle { width: 10, ... }]
sort_by_key called closure 4 times (sample)
```

反例探针（`D:/tmp/rust_probe/closure_capture_err.rs`）复现 TRPL 示例 13-8 与 `Fn` 约束：

```rust
let mut sort_operations = vec![];
let value = String::from("closure called");
list.sort_by_key(|r| {
    sort_operations.push(value);   // 把捕获的 value 移出闭包 → 只有 FnOnce
    r.width
});

let mut count = 0u32;
need_fn(|r: &Rectangle| { count += 1; r.width });  // 修改捕获值 → 是 FnMut，不是 Fn
```

诊断（关键行）：

```text
error[E0507]: cannot move out of `value`, a captured variable in an `FnMut` closure
   |
18 |     let value = String::from("closure called");
   |         -----   ------------------------------ move occurs because `value` has type `String`, which does not implement the `Copy` trait
   |         |
   |         captured outer variable
19 |     list.sort_by_key(|r| {
   |                      --- captured by this `FnMut` closure
20 |         sort_operations.push(value);
   |                              ^^^^^ `value` is moved here
   |
help: `Fn` and `FnMut` closures require captured values to be able to be consumed multiple times, but `FnOnce` closures may consume them only once
   --> .../library/alloc/src/slice.rs:249:12
   |
249 |         F: FnMut(&T) -> K,
   |            ^^^^^^^^^^^^^^

error[E0594]: cannot assign to `count`, as it is a captured variable in a `Fn` closure
   |
26 |     need_fn(|r: &Rectangle| {
   |     ------- --------------- in this closure
   |     |
   |     expects `Fn` instead of `FnMut`
27 |         count += 1;
   |         ^^^^^^^^^^ cannot assign
```

两段诊断正好把边界钉死：**传参不影响 trait；捕获值怎么用才影响 trait。**

### 对应文档规则

TRPL 第 13.1 节原文：

> 闭包捕获和处理环境中的值的方式会影响闭包实现哪些 trait，而 trait 是函数和结构体指定它们可以使用哪些类型闭包的方式。根据闭包体如何处理这些值，闭包会自动、渐进地实现一个、两个或全部三个 `Fn` trait。
>
> `FnOnce` 适用于至少可以被调用一次的闭包。……一个会将捕获的值移出闭包自身的闭包只能实现 `FnOnce`。
>
> `FnMut` 适用于不会将捕获的值移出闭包自身但可能会修改捕获的值的闭包。这类闭包可以被调用多次。
>
> `Fn` 适用于既不会将捕获的值移出闭包自身也不会修改捕获的值的闭包，以及不从环境中捕获任何值的闭包。
>
> `sort_by_key` 被定义为接收一个 `FnMut` 闭包的原因是它会多次调用这个闭包：对 slice 中的每个元素调用一次。闭包 `|r| r.width` 不捕获、修改或将任何东西移出它的环境，所以它满足 trait 约束的要求。

TRPL 示例 13-4 / 13-5 也佐证了“环境”的含义：`|| println!("From closure: {list:?}")` 捕获了 `list` 的**不可变引用**；`|| list.push(7)` 捕获了 `list` 的**可变引用**。这两处 `list` 都是闭包定义处 `main` 的局部变量，而不是调用方传入的参数。

### 易混点

1. **“参数来自外部”不等于“捕获”**：`r` 确实由 `sort_by_key` 这个外部函数提供，但在闭包内部它已经是竖杠绑定的参数，不是自由变量。判据是上面那句话——看闭包体里的名字是否既非参数、又非闭包内局部声明。
2. **`move` 不等于 `FnOnce`**：`move` 只把捕获方式从“借用”改成“按值拿走”，并不代表只能调用一次。探针 D 中 `move` 捕获了 `String`，但闭包体只是借用打印它，仍是 `Fn`。只有当闭包体**消费掉**捕获值（如 `push(value)`）时才降级为 `FnOnce`。
3. **参数类型可省略**：`|r| r.width` 中 `r` 的类型由 `sort_by_key` 的 `FnMut(&T) -> K` 推断为 `&Rectangle`。写 `|r: &Rectangle|` 更明确，但通常不需要。
4. **`r.width` 是复制不是移动**：`u32` 实现 `Copy`，所以返回的是值副本；若字段是非 `Copy` 类型，`|r| r.name` 会尝试把字段移出借用而报错。
5. **调用次数是实现细节**：上面探针观察到 3 个元素调用了 4 次闭包，这是当前标准库排序实现的行为，不是语言保证，不要写进测试断言。
6. **想统计调用次数怎么办**：用 TRPL 示例 13-9 的写法——在环境里放 `let mut operations = 0;`，闭包体只做 `operations += 1`。它捕获 `&mut u32`，满足 `FnMut`，可以被调用任意多次。

### 类比

把闭包想成一台加工机：**参数**是每次调用时由调用方送进来的原料（这里是 `&Rectangle`），用完即换；**捕获**是机器出厂时顺手装进自带料仓的备用料（定义处作用域里的变量），跟着机器走。`|r| r.width` 这台机器料仓是空的，只靠每次送进来的原料量出宽度，所以能被反复调用。如果料仓里装的是一次性燃料（闭包体把 `String` 消费掉），机器就只能启动一次——那就是 `FnOnce`。

---

## 问题 5：`Write(String)` 到底占多大空间？TRPL 为什么不说清楚 enum 的标签和对齐？

- 记录日期：2026-12-20
- 参考文档：<https://kaisery.github.io/trpl-zh-cn/ch15-01-box.html>（“计算非递归类型的大小”与“Box 允许创建递归类型”）、[`String` 文档](https://doc.rust-lang.org/std/string/struct.String.html)、[`std::mem::size_of` 文档](https://doc.rust-lang.org/std/mem/fn.size_of.html)
- 复现环境：`rustc 1.100.1 (20ddd0171 2026-11-25)`，edition 2024，64 位 Windows

### 问题代码

```rust
enum Message {
    Quit,
    Move { x: i32, y: i32 },
    Write(String),
    ChangeColor(i32, i32, i32),
}
```

TRPL 原文：“因为 enum 实际上只会使用其中的一个变体，所以 `Message` 值所需的空间等于储存其最大变体的空间大小。”那么这个例子里 `Write(String)` 需要多大？为什么原文到这儿就不往下说了？

### 结论

1. **`String` 本身固定 24 字节**（64 位）：三个 8 字节字段——指向堆缓冲区的指针、容量、长度。堆上真正的字符数据**完全不计入** enum 的大小。所以写 `"a"` 还是写 10000 个字符，`size_of_val` 都是 24。
2. **本例中整个 `Message` 恰好也是 24 字节**，`align_of::<Message>() = 8`。原因不是“取最大变体”这么简单，而是编译器把**变体标签（discriminant）编码进了 `String` 的 niche**（不会出现的无效值），所以标签没有额外占空间。
3. **“等于最大变体大小”不是通用公式**。把 `String` 换成同样 24 字节但没有 niche 的 `[u8; 24]`，`enum` 立刻变成 **28 字节**（1 字节标签 + 3 字节填充 + 24 字节数据）。TRPL 这句话在这一个例子里数值上碰巧成立。
4. **它为什么“避而不谈”**：这节的主题是“用 `Box` 解决递归类型”，`Message` 只是用来对比“非递归类型大小可计算”。完整布局（标签、对齐、niche）会打断主线，作者选择了跳过的写法。但对学习者来说，这个疑问很合理——跳过之后反而容易把“最大变体大小”记成普适规则，也会看不懂“为什么 `String` 能让 enum 保持固定大小”。

### 图：24 字节句柄 + niche 标签，以及三种最大变体的对照

![Message 枚举的真实大小与 niche 优化](pic/enum-message-size.svg)

### 分阶段理解

1. **一般规则**：`enum` 的大小 ≈ 变体标签 + 最大变体的数据 + 对齐填充。标签用来在运行时区分当前是哪个变体（如 `Quit=0`、`Move=1`、`Write=2`、`ChangeColor=3`）。TRPL 省略了这一项。
2. **`String` 是固定大小的句柄**：24 字节 = 三个 `usize`。它拥有的字符在堆上，长度可以变，但句柄本身永远 24 字节。这回答了问题本身：`Write(String)` 在 enum 里占用的就是这 24 字节，不是字符串内容的字节数。
3. **niche 优化让标签“免费”**：`String` 内部字段存在不可能出现的取值（实测中编译器把标签写进容量字段的最高位：`Quit` 为 `0x8000_0000_0000_0000`，`Move` 为 `0x8000_0000_0000_0001`，`ChangeColor` 为 `0x8000_0000_0000_0003`，而 `Write` 是正常的容量值）。于是 24 字节里既存了 `String`，又顺带编码了“当前是哪个变体”，不需要第 25 字节。
4. **换成无 niche 的类型就露馅**：`[u8; 24]` 的每个字节组合都是合法的，没有空闲值可以借，编译器只能老老实实加标签。而 `[u8; 24]` 对齐为 1，但其他变体含 `i32`，整体对齐为 4，于是 1 + 3 填充 + 24 = 28 字节。
5. **接到 TRPL 的主线**：递归 enum `Cons(i32, List)` 无法计算大小，因为展开永远停不下来（E0072）。`Box<List>` 只是一个指针，大小固定且可知，所以插入 `Box` 就打破了循环。这里真正关键的性质是“**指针大小与指向的数据量无关**”——和 `String` 固定 24 字节是同一个思路的两种体现。

### 实测

主探针（`D:/tmp/rust_probe/enum_message_size.rs`）：

```text
size_of::<String>()           = 24
align_of::<String>()          = 8
size_of::<Message>()          = 24
align_of::<Message>()         = 8
size_of::<JustQuit>()         = 0
size_of::<JustMove>()         = 8
size_of::<JustChangeColor>()  = 12

Write(String len=    0) -> size_of_val = 24, heap buffer = 0
Write(String len=    1) -> size_of_val = 24, heap buffer = 1
Write(String len=   10) -> size_of_val = 24, heap buffer = 10
Write(String len=10000) -> size_of_val = 24, heap buffer = 10000
```

内存字节观察（小端，当前编译器实现，仅作理解用）：

```text
Quit             = [00,00,00,00,00,00,00,80, 00,...]   // 最高位标记 Quit
Move {1,2}       = [01,00,00,00,00,00,00,80, 01,00,00,00, 02,00,00,00, ...]
Write("a")       = [01,00,00,00,00,00,00,00, <指针8B>, 01,00,00,00,00,00,00,00]
ChangeColor      = [03,00,00,00,00,00,00,80, 01,...02,...03,...]
```

对照探针（`D:/tmp/rust_probe/enum_no_niche.rs`）：

```text
size_of::<[u8; 24]>()      = 24
size_of::<Box<String>>()   = 8

Message-like NoNiche       = 28, align = 4   // Write([u8; 24])
Message-like WithBox       = 16, align = 8   // Write(Box<String>)
size_of::<Option<&u8>>()   = 8               // 经典 niche 优化
size_of::<SmallEnum>()     = 1               // 两个无数据变体，单字节标签
```

`Box<String>` 只有 8 字节却仍然得到 16 字节的 enum，是因为空指针这一种 niche 值不足以区分 4 个变体，当前编译器选择使用显式标签（1 字节 + 7 字节填充 + 8 字节指针）。

### 对应文档规则

TRPL 第 15.1 节原文：

> 当 Rust 需要知道要为 `Message` 值分配多少空间时，它可以检查每一个变体并发现 `Message::Quit` 并不需要任何空间，`Message::Move` 需要足够储存两个 `i32` 值的空间，依此类推。因为 enum 实际上只会使用其中的一个变体，所以 `Message` 值所需的空间等于储存其最大变体的空间大小。
>
> 因为 `Box<T>` 是一个指针，Rust 总是知道 `Box<T>` 需要多少空间：指针的大小并不会随它指向的数据量而变化。

TRPL 没有说的是：`enum` 还需要标签和满足对齐；编译器可以利用 niche 把标签藏起来；`String` 是固定大小的句柄，堆数据不计入。这些属于布局实现细节，标准库只承诺可以通过 `size_of` / `align_of` 查询当前结果，**不承诺字段顺序或字节编码长期不变**。

### 易混点

1. **24 字节不是字符串内容的长度**：`String` 是“指针 + 容量 + 长度”的句柄，堆上的字符不属于 enum 值本身。移动 `Message::Write(s)` 只复制这 24 字节，堆缓冲区留在原处，所有权随之转移（呼应问题 2 的所有权语义）。
2. **“最大变体大小”只是简写**：完整公式要算标签和对齐；niche 优化可能让标签免费，但不是每个类型都有 niche。
3. **字节布局不要依赖**：上面 dump 出的字段顺序和标签编码是当前 rustc 的实现选择，换版本或换目标平台可能变化。可依赖的是 `size_of` 的结果和类型语义。
4. **`String` 与 `Box<String>` 不同**：前者 24 字节且含长度/容量，后者 8 字节只存指针。把 `Write(String)` 改成 `Write(Box<String>)` 会让 enum 从 24 降到 16，但失去了直接的长度信息，需要解引用才能拿到字符串。
5. **TRPL 不是“错了”，是“没展开”**：它要解释的是“递归类型为什么算不出大小”，`Message` 只是陪衬。但读者追问布局并不过分——理解 niche 之后，才能明白为什么固定大小句柄 + 间接存储是 Rust 里反复出现的模式。
6. **空变体也不是真的“零成本”**：`Quit` 单独看数据为 0，但在 enum 里必须能被识别，所以要么占标签字节，要么借用别人的 niche。

### 类比

把 `String` 想成一张 **24 字节的借书证**：上面只写书名在书架上的位置、已借页数和可借总页数，书本身在堆上书架上，厚度随意。`Message` 则是一本统一厚度的活页夹——24 字节刚好够夹下最大的那张借书证；而“当前夹的是哪一页”这个标签，被巧妙地印在借书证上永远不会用到的那个角（niche）上，所以活页夹不用变厚。换成一张每个角落都可能写字的纸（`[u8; 24]`），就没地方印标签，只能额外加一页——于是变成 28 字节。

---

## 问题 6：每个 `tx` 在代码块结束时都 drop，会不会各自「发送一个 None」让 `rx_fut` 提前退出？

- 记录日期：2026-12-26
- 参考文档：<https://kaisery.github.io/trpl-zh-cn/ch17-02-concurrency-with-async.html>（示例 17-11 / 17-12 / 17-13，"将所有权移入 async 代码块"与"使用 `join!` 宏合并多个 future"）
- 复现环境：`rustc 1.98.1 (48a229cea 2026-09-01)`，edition 2024，tokio 1.50.0 `mpsc::unbounded_channel`

### 问题代码

TRPL 示例 17-13（两个发送 future + 一个接收 future）：

```rust
let (tx, mut rx) = trpl::channel();

let tx1 = tx.clone();
let tx1_fut = async move {
    let vals = vec![
        String::from("hi"), String::from("from"),
        String::from("the"), String::from("future"),
    ];
    for val in vals {
        tx1.send(val).unwrap();
        trpl::sleep(Duration::from_millis(500)).await;
    }
};

let rx_fut = async {
    while let Some(value) = rx.recv().await {
        println!("received '{value}'");
    }
};

let tx_fut = async move {
    let vals = vec![
        String::from("more"), String::from("messages"),
        String::from("for"), String::from("you"),
    ];
    for val in vals {
        tx.send(val).unwrap();
        trpl::sleep(Duration::from_millis(1500)).await;
    }
};

trpl::join!(tx1_fut, tx_fut, rx_fut);
```

原文说："两个负责发送消息的 async 代码块都必须写成 `async move`，这样当代码块结束时，`tx` 和 `tx1` 都会被 drop。否则，我们又会回到一开始那个无限循环的问题。"

由此产生的疑问：如果每个 `tx` 结束时 drop 就"发送 `None`"，那么 `rx_fut` 在收到第一个 `tx` 结束发出的 `None` 时，不就退出循环、不再处理另一个 `tx` 发来的消息了吗？

### 结论

**不会。前提本身不成立：`drop` 一个 `tx` 并不会"发送 `None`"。**

1. **`None` 不是一种可以被发送的消息。** `tx.send(value)` 只能发送 `T`，接收端把它包装成 `Some(value)`；通道里从不流动 `None`。`None` 是 `rx.recv().await` 在**通道已关闭且缓冲区已排空**时的返回值，是一个"结束标志"，不是一条消息。
2. **通道关闭的条件是"所有发送端都被 drop"**（或接收端调用 `rx.close()`），不是"任意一个发送端被 drop"。多生产者 mpsc 内部维护一个发送端计数：`tx.clone()` 使计数 +1，每个 `Sender` 被 drop 使计数 −1；**只有计数从 1 归 0 时通道才关闭**。
3. 所以在示例 17-13 里，`tx1_fut` 先结束、`drop(tx1)` 只把计数从 2 降到 1，`tx` 还活着，通道仍然打开。`rx.recv().await` 不会返回 `None`，会继续接收 `tx` 后续发来的 `"more" / "messages" / "for" / "you"`。直到 `tx_fut` 也结束、`drop(tx)` 让计数归零，缓冲消息收完后 `recv()` 才返回 `None`，`while let` 退出，`join!` 完成，程序正常结束。
4. **这恰好解释了为什么两个块都必须 `async move`**：若有任何一个块用普通 `async`（只借用 `tx` / `tx1`），那个 `Sender` 就不会随块结束而 drop，而是活到外层 `block_on` 块结束；计数永远归不了零，`rx_fut` 永远等不到 `None`，`join!` 永远不完成——又回到示例 17-11 的死锁（TRPL 称"无限循环"）。

### 图：发送端计数与 `None` 的出现时机

![多生产者 channel 的发送端计数时间线](pic/async-tx-drop-none.svg)

### 分阶段理解

1. **创建与克隆**：`let (tx, mut rx) = trpl::channel();` 时发送端计数 = 1；`let tx1 = tx.clone();` 后计数 = 2。`tx` 和 `tx1` 是**同一个通道**的两个句柄，往里发的消息都进同一个队列。
2. **两个 `async move` 转移所有权**：`tx1` 被 move 进 `tx1_fut`，`tx` 被 move 进 `tx_fut`。这意味着两个 `Sender` 的生命周期分别绑定在两个 future 上，future 一结束，其捕获的 `Sender` 立即被 drop。
3. **第一个发送块结束**：`tx1_fut` 跑完循环，`tx1` drop → 计数 2 → 1。此时 channel 未关闭，正在等待的 `rx.recv().await` 不会被唤醒为 `None`，而是继续等 `tx` 的消息。所以**不会提前退出**。
4. **第二个发送块结束**：`tx_fut` 跑完循环，`tx` drop → 计数 1 → 0。通道关闭；接收端先把队列里剩余消息逐个以 `Some(value)` 交付完，下一次 `recv()` 才返回 `None`。
5. **`while let` 退出 → 链式解锁**：`rx_fut` 完成 → `join!` 的三个 future 全部完成 → 外层 `block_on` 结束 → 程序退出。整个链条的"起点开关"就是"所有发送端 drop"。
6. **反观示例 17-11 的死锁**：`tx_fut = async { ... tx.send(...) ... }` 只借用 `tx`，`tx` 的所有者仍是外层 `block_on` 块。于是：`tx` drop 需要外层块结束 → 外层块结束需要 `join` 完成 → `join` 完成需要 `rx_fut` 结束 → `rx_fut` 结束需要 `recv()` 返回 `None` → `None` 需要 `tx` drop……闭环，永远卡住。改成 `async move` 就是把 `tx` 的所有权提前交给 `tx_fut`，让它在 `join` 尚未结束时就能 drop，从而打破闭环。

### 实测

用 tokio 的 `mpsc::unbounded_channel`（与 `trpl::channel` 底层的 `futures::channel::mpsc::unbounded` 同为多生产者、无界、靠 drop 关闭，语义一致）复现，完整代码在 `D:/tmp/rust_probe/async_tx_drop/`。

**场景 A**：两个 `async move` 发送块，延迟不同，`tx1_fut` 先结束：

```text
received 'hi'
received 'more'
received 'from'
received 'the'
received 'future'
received 'messages'
tx1_fut 结束，tx1 被 drop（此时 tx 仍存活）
received 'for'
received 'you'
tx_fut 结束，tx 被 drop（此时所有发送端都归零）
rx_fut 收到 None，循环退出
```

关键证据：`tx1_fut 结束，tx1 被 drop` **之后**，`rx_fut` 又收到了 `'for'` 和 `'you'`（来自仍存活的 `tx`），并没有因为 `tx1` 的 drop 而提前退出；`None` 直到两个发送端都 drop 才出现。

**场景 B**：逐个 drop 直接观察 `recv()` 的返回：

```text
drop(tx1) 后立刻 recv = Some("tx1-msg")
try_recv = Err(Empty) (Err(Empty) 表示通道仍开，不是 Closed)
tx 仍可发送，recv = Some("tx-msg")
drop(tx) 后 recv = None
```

`Err(Empty)` 与 `Err(Disconnected)` 的区分直接证明：`drop(tx1)` 后通道仍是 **Empty（开着但暂无消息）**，而不是 **Closed（已断开）**。

**场景 C（对照）**：只把 `tx1` 写成 `async move`，`tx` 块用普通 `async`（借用），用 300ms `timeout` 避免真死等：

```text
tx1_fut 结束，tx1 已 drop
received 'from tx1'
received 'from tx'
超时：rx_fut 仍卡在 recv().await，因为 tx 被借用、未 drop，通道不关闭
```

证明只要漏掉一个 `async move`，通道就不关闭，正是原文警告的"无限循环"。

### 对应文档规则

TRPL 第 17.2 节原文：

> `rx.recv` 调用产生一个 `Future`，我们会 await 它。运行时会暂停 `Future` 直到它就绪。一旦消息到达，future 会解析为 `Some(message)`，每次消息到达时都会如此。**当信道关闭时，不管是否有 *任何* 消息到达，future 都会解析为 `None` 来表明没有更多的值了**，我们也就应该停止轮询，也就是停止等待。
>
> 只有当等待 `rx.recv` 的结果变成 `None` 时，`while let` 循环才会结束。只有在信道另一端关闭后，等待 `rx.recv` 才会返回 `None`。只有在我们调用 `rx.close`，或者发送端 `tx` 被 drop 时，信道才会关闭。
>
> 两个负责发送消息的 async 代码块都必须写成 `async move`，这样当代码块结束时，`tx` 和 `tx1` 都会被 drop。否则，我们又会回到一开始那个无限循环的问题。

注意 TRPL 为简洁起见，把"关闭"与"某一端 drop"说得比较简略；准确语义是**全部发送端句柄都被 drop（或 `rx.close()`）**才算通道关闭。原文那句"当信道关闭时，不管是否有任何消息到达……解析为 `None`"也要结合"缓冲区已排空"来理解：已入队的消息会先以 `Some` 全部交付，`None` 出现在最后，因此不会截断其它 `tx` 的消息。

### 易混点

1. **"drop 发送端"≠"发送一条 None 消息"**：前者是减少发送端计数、可能在归零时关闭通道；后者是往队列里塞数据。多生产者 channel 里，`None` 由接收端在关闭后自行产生，与某一个具体 `tx` 无关。
2. **关闭是"全员到齐"而非"先到先关"**：`tx.clone()` 出来的每个句柄都是通道存活的凭证。实测场景 B 的 `Err(Empty)` vs `Err(Disconnected)` 就是这条规则的分界。
3. **`None` 不会抢在缓冲消息前面**：通道关闭后，队列里已发送的消息仍会被 `Some` 依次取出；`None` 只在队列空了之后出现。所以即便两个发送块结束时间交错，所有消息都会被收到（示例 17-13 的输出正是 8 条全收）。
4. **`async` 与 `async move` 的差别在所有权，不在执行顺序**：`async` 借用外部 `tx`，`tx` 活到外层作用域结束；`async move` 把 `tx` 挪进 future，future 结束即 drop。这不是"提前发信号"，而是"提前释放句柄"。
5. **`rx.close()` 是另一条关闭路径**：接收端主动调用 `close()` 后，即便还有 `tx` 存活，`recv()` 也会在排空缓冲后返回 `None`；示例 17-13 没有调用它，完全靠 drop 触发关闭。
6. **`trpl::channel` 与 `std::sync::mpsc` 通则相同**：同步版 `Receiver::recv()` 返回 `Err(RecvError)`（通道断开）的条件同样是所有 `Sender` 被 drop；异步版只是把"阻塞等待"换成"返回 `Option<T>` 的 future"。

### 类比

把 channel 想成一条**有多把投递钥匙的收件箱**：`tx.clone()` 是多配了一把钥匙，`rx` 是守在箱边的收件人。某把钥匙被销毁（`drop(tx1)`），只是少了一个能投信的人，箱子照常可用，收件人继续等后面的信——**销毁钥匙不会往箱子里投一张"停收通知"**。只有当**所有钥匙都销毁**、再也没人能投信时，收件人才在把箱里剩余的信全部取完后宣布"没有更多了"（`None`）。`async move` 的作用，就是让每个发送任务干完活时顺手把自己那把钥匙交回销毁；如果哪个任务只借用钥匙不交回（`async`），钥匙就一直挂在外层手里，收件人便会永远等下去。

---

## 问题 7：Rust 的 async future 跑在运行时上，是不是类似 Java 的 `Runnable` 跑在虚拟线程上？

- 记录日期：2026-12-26
- 参考文档：<https://kaisery.github.io/trpl-zh-cn/ch17-02-concurrency-with-async.html>、[JEP 444: Virtual Threads](https://openjdk.org/jeps/444)、[Tokio 文档](https://tokio.rs/tokio/tutorial)、[Rust 标准库 `std::future::Future`](https://doc.rust-lang.org/std/future/trait.Future.html)
- 说明：概念对照题，不涉及 rustc 实测；用两边等价写法做代码对照

### 提问与对照代码

把"同样的并发任务"分别用 Java 虚拟线程和 Rust async 写出来，直观感受差别：

```java
// Java 21+：Runnable 是同步阻塞代码，虚拟线程是调度单位
try (var executor = Executors.newVirtualThreadPerTaskExecutor()) {
    executor.submit(() -> {
        var data = blockingHttpClient.send(request); // 阻塞 I/O
        System.out.println(data);
    });
}
```

```rust
// Rust：async 块编译成 Future（惰性状态机），由 tokio 调度
tokio::spawn(async {
    let data = async_http_client.send(request).await.unwrap(); // 显式 .await
    println!("{data}");
});
```

表面都在"把一段工作交给运行时并发执行"，但两者的层次与挂起机制并不对等。

### 结论

**方向对，但错位了一层，而且"怎么挂起"是根本不同的。**

1. **大方向确实像**：都是"用少量 OS 线程承载大量并发任务，遇到等待就挂起、把线程让给别的任务"，写起来都像顺序代码。
2. **对应物错位**：Java 里"跑在虚拟线程上"的 `Runnable` 是**同步阻塞代码**，虚拟线程是**有栈的调度单位**；Rust 里 `Future` 不是线程，而是编译器把 `async` 编译出来的**无栈状态机**（惰性、`poll` 才推进的值）。真正勉强对应"虚拟线程"的是 `tokio::spawn` 包出来的 **Task**（调度单位），`Future` 更像"待执行的计算描述"。准确说法不是"future 跑在虚拟线程上"，而是 **future 被包成 task，由 executor 在 worker 线程上反复 poll**。
3. **挂起机制本质不同**：Java 虚拟线程有独立调用栈（stackful continuation），遇到阻塞 I/O / `sleep` / `park` 时 **JVM 自动把整个栈 unmount** 下载体线程，就绪再 remount，老式阻塞代码不用改就能高并发；Rust 是**无栈**的，编译器在每处 `.await` 生成挂起点、把跨 await 的局部变量打包进状态机，`poll` 返回 `Pending` 时把 `Waker` 注册给 reactor，executor 转去 poll 别的 task——**必须显式 `.await` 且调用异步 I/O**，否则不让出。
4. **阻塞后果相反（最实用的一条）**：虚拟线程里做阻塞 I/O 是安全的（JVM 替你卸载）；Rust async 的 worker 线程里一旦阻塞，会**卡死整个 worker 线程**，拖慢同线程上所有其他 task，必须用 `spawn_blocking` 隔离。

### 图：层次对照

![Java 虚拟线程与 Rust async 的层次对照](pic/java-virtual-thread-vs-rust-async.svg)

### 分阶段理解

1. **Java 侧的四层**：`Runnable.run()`（同步代码）→ 虚拟线程（有栈、可被 JVM 挂起/恢复的调度单位）→ 载体线程（ForkJoinPool 里的平台/OS 线程）→ JVM 调度器负责 mount/unmount。
2. **Rust 侧的四层**：`Future` / `async {}`（无栈状态机，惰性）→ Task（`tokio::spawn` 包装，调度单位）→ worker 线程（少量 OS 线程池）→ Executor 反复 `poll` 并在 `Waker` 唤醒时重新入队。
3. **"像"在哪**：都用少量 OS 线程跑大量任务（用户态调度），都避免"一并发单元一 OS 线程"的开销，都能写出顺序风格的代码。
4. **"挂起"这一步分道扬镳**：Java 在**线程层**由 JVM 自动卸载整个栈；Rust 在**语言层**由编译器把挂起点写进状态机，靠显式 `.await` 触发。
5. **运行时归属与约束**：Java 虚拟线程是 JVM 内置；Rust 标准库只提供 `Future` / `Waker` / `Context` 抽象，**executor 是第三方库**（tokio、async-std 等），这正是 TRPL 要自己写 `trpl::block_on` 的原因。Rust 还把 `Send` / `'static` 变成编译期约束（跨线程 spawn 必须满足），Java 主要靠运行时与规约。

### 代码与机制对照

| 维度 | Java 虚拟线程（JDK 21+） | Rust async（tokio） |
|------|--------------------------|----------------------|
| 工作单元 | `Runnable` / `Callable`，同步阻塞代码 | `Future` / `async {}`，无栈状态机 |
| 调度单位 | 虚拟线程（有独立栈，continuation） | Task（`spawn` 包装 future，无栈） |
| 底层线程 | 载体线程（ForkJoinPool 平台线程） | worker 线程（OS 线程池） |
| 调度者 | JVM 调度器，内置 | Executor，第三方 crate |
| 挂起触发 | 阻塞 I/O / `sleep` / `park` 自动 unmount | 显式 `.await` 且子 future 返回 `Pending` |
| 恢复方式 | I/O 就绪后 JVM remount | `Waker.wake()` 把 task 放回就绪队列 |
| 代码改造 | 基本不用改，阻塞库直接受益 | 必须换成异步库并标 `.await`（async 有"传染性"） |
| 误用阻塞 I/O | 安全，JVM 卸载 | 卡死 worker 线程，需 `spawn_blocking` |
| 编译期约束 | 无跨线程类型约束，靠运行时 | `Send` / `'static` 编译期检查 |

### 对应文档规则

TRPL 第 17.2 节对 `trpl::channel` 的说明可作旁证：

> `std::mpsc::channel` 中的同步 `Receiver::recv` 方法阻塞执行直到它接收一个消息。`trpl::Receiver::recv` 则不会阻塞，因为它是异步的。不同于阻塞，它将控制权交还给运行时，直到接收到一个消息或者信道的发送端关闭。

这正是 Rust 的立场：**阻塞与让出是两件事，异步 API 通过返回 future + `.await` 显式把控制权交还运行时**；而 Java 虚拟线程的目标恰恰是"让阻塞 API 自己变得可让出"。

### 易混点

1. **不要把 `Future` 当成"轻量线程"**：`Future` 本身是惰性的值，不 spawn、不 poll 就什么都不会发生；它甚至不占用线程。调度单位是 Task，不是 Future。
2. **`.await` 不是"切换线程"**：它只是尝试 poll 一个子 future；若 `Pending` 就把当前 task 挂起、让 executor 去跑别的 task，恢复后可能落在同一个也可能落在另一个 worker 线程上。
3. **"异步"不等于"自动并发"**：呼应问题 6 前面的示例 17-10，单个 async 块内的 `.await` 线性执行；要并发需 `join` / `spawn`。
4. **虚拟线程也不是银弹**：某些操作（如 `synchronized` 块、native 调用，在部分 JDK 版本）会 **pin** 住载体线程，使其无法卸载；CPU 密集型任务用虚拟线程也不会变快，因为挂起只发生在阻塞点。
5. **同步代码调异步的桥接**：Rust 里同步 `main` 要用 `block_on` 或 `#[tokio::main]` 进入异步上下文；Java 虚拟线程则没有"函数颜色"之分，全套同步 API 照用。
6. **生态差异**：Java 靠 JUC + 既有阻塞库即可；Rust 异步 I/O 需要 tokio 等运行时及其配套异步库（如 `tokio::fs` 而非 `std::fs`），选型时要确认库是否异步。

### 类比

把运行时想成一家**餐厅**：OS 线程是**厨师**（数量少、成本高）。

- Java 虚拟线程像**带完整做法清单的订单**：厨师做到某一步要等烤箱（阻塞 I/O），就把整张清单连同当前进度一起挂到墙上，转身去做别的订单，烤箱好了再拿回来接着做——**清单自带上下文，服务员（JVM）自动搬运**。
- Rust 的 Future 像**被切成若干"做到这里交给下一道工序"的流水线卡片**：哪一步会停下来等待，是**写卡片时就标好的 `.await`**；调度员（executor）只在这些标记点把卡片收走、等 `Waker` 通知再发回。若某张卡片偷偷做了一件阻塞的笨活（同步 I/O），就会把一个厨师占死，所以得把这种活单独丢给 `spawn_blocking` 的后厨。

一句话记忆：**「虚拟线程 ≈ Task」，「Runnable ≈ Future/async 块」；但 Java 挂有栈且自动，Rust 挂状态机且显式。**

---

## 问题 8：Rust 的 async 实现了异步又没有回调扰乱代码逻辑，相比 Java 优点不言而喻，对吗？

- 记录日期：2026-12-26
- 参考文档：<https://kaisery.github.io/trpl-zh-cn/ch17-02-concurrency-with-async.html>、[JEP 444: Virtual Threads](https://openjdk.org/jeps/444)、[Rust 标准库 `std::future::Future`](https://doc.rust-lang.org/std/future/trait.Future.html)、[`Waker`](https://doc.rust-lang.org/std/task/struct.Waker.html)
- 说明：概念辨析题，紧接问题 7，不涉及 rustc 实测

### 提问

顺着问题 7：Rust 用 `async/await` 实现了异步，却没有回调来扰乱代码书写逻辑，相比 Java 优点不言而喻，这个理解对吗？

### 结论

**大方向对，但有两处需要把话说准，否则容易把"优点"归因错地方。**

1. **对的部分**：`async/await` 让异步代码**顺序书写**，没有 `CompletableFuture.thenApply(...).thenCompose(...)` 那种层层嵌套的回调链，错误还能用 `?` 一路传播，可读性优势明显。
2. **校正一："没有回调" ≠ 底层没有回调，而是"不用你手写回调"。** 回调被下沉到了编译器和运行时：编译器把 `async` 编译成状态机，`.await` 返回 `Pending` 时把 `Waker` 注册给 reactor，I/O 就绪后 `Waker.wake()` 回调 executor 重新 `poll`。准确说法是**消灭了回调地狱，不是消灭了回调**——`async/await` 本质是把回调式代码自动翻译成状态机的语法机制。
3. **校正二："相比 Java"要看跟哪种写法比。** Java 有两条异步路线：跟 `CompletableFuture` / NIO 回调式比，Rust 优势确实明显；但跟 JDK 21+ **虚拟线程**比，Java 写的是纯同步阻塞代码，连 `.await` 都不用写、连 async 函数颜色传染都没有，在"不扰乱代码逻辑"这一点上反而**更彻底**。所以"无回调"不是 Rust 相对 Java 的独有优势。

### 图：回调下沉与三种写法的对比

![Rust async 的无回调含义与 Java 对比](pic/rust-async-vs-java-callback.svg)

### 分阶段理解

1. **你写的那一层**：`let x = foo().await;` 看起来是直线、顺序的代码，看不到任何回调函数，这是 `async/await` 语法带来的可读性。
2. **编译器做的那一层**：`async` 被编译成一个实现 `Future` 的无栈状态机；每处 `.await` 是一个挂起点，跨 `.await` 的局部变量被打包进状态机。
3. **运行时做的那一层**：`poll` 返回 `Pending` 时把 `Waker` 交给 reactor（如 epoll / io_uring）；事件就绪后调用 `Waker.wake()`，executor 把 task 重新入队并再次 `poll`。这就是那个"被藏起来的回调"。
4. **与 Java 两条路线的位置**：`CompletableFuture` 把回调显式留给程序员；虚拟线程把挂起/恢复下沉到 JVM（有栈 continuation）；Rust 把回调下沉到 `Waker` + 编译期状态机。三者都在"减少手写回调"，只是下沉的层次不同。

### Rust async 真正的独门优势

| 优势 | 说明 |
|------|------|
| **零成本状态机** | future 编译成无栈状态机，大小编译期可知，无额外线程栈、无 GC、无堆分配（除非 `Box::pin`） |
| **编译期安全** | `Send` / `'static` 把"能否跨线程"前移到编译期，配合所有权消除数据竞争 |
| **运行时可换 / 可嵌入** | `Future` 是语言级统一 trait，tokio / async-std / embassy 都能实现，甚至 `no_std` 嵌入式 |
| **确定的资源开销** | 没有 JVM、没有虚拟线程挂载/卸载开销，适合高性能网络服务与资源受限场景 |

### 代价（不是白拿的）

- **函数颜色传染**：async 函数只能在 async 上下文调用，一路传染到 `main`；同步代码要调异步得 `block_on` 或 `spawn_blocking` 桥接。
- **显式 `.await` + 异步库生态**：每个异步点都要写 `.await`，且整条 I/O 链都得换成异步版（`tokio::fs` 而非 `std::fs`）；漏写 `.await` 不报错但会改变行为，误用阻塞 API 会卡死 worker 线程（呼应问题 7）。
- **调试与心智成本**：状态机、`Pin`、生命周期、异步栈追踪，比同步代码复杂。

### 对应文档规则

TRPL 第 17.2 节对 `trpl::block_on` 的说明可作旁证：

> 因为这些 async 代码都运行在传给 `trpl::block_on` 的 async 代码块里，所以块中的所有内容都可以避免阻塞。不过，块*外部*的代码则会阻塞，直到 `block_on` 返回为止。这正是 `trpl::block_on` 的意义所在：它让你可以*选择*在哪一处对一组 async 代码进行阻塞，从而也就决定了在什么地方切换同步和异步代码。

这正体现了 Rust 的立场：**同步与异步的边界是显式、由程序员掌控的**；`async` 与 `await` 把挂起点写进类型与代码，而不是像 Java 虚拟线程那样由 JVM 在阻塞点自动切换。

### 易混点

1. **"无回调"是开发体验，不是实现机制**：底层靠 `Waker` 回调驱动，只是不用手写；把 `async/await` 理解成"彻底没有回调"会看不懂 executor 和 `Waker` 的作用。
2. **"无回调"不是 Rust 相对 Java 的独有卖点**：虚拟线程在"不写回调、连 `.await` 都不写"上更彻底；Rust 的独有卖点是零成本、编译期安全、无 GC 可嵌入。
3. **`.await` 是挂起点，不是"切换到另一个线程"**：可能仍在同一 worker 上继续，也可能被调度到别的 worker；它只表示"此处可让出控制权"。
4. **顺序书写 ≠ 自动并发**：单个 async 块内 `.await` 线性执行（呼应问题 6 前的示例 17-10），要并发需 `join` / `spawn`。
5. **优点与代价同源**：正因为 Rust 把挂起点显式化、编译期确定，才有零成本与编译期安全；代价就是颜色传染和必须显式 `.await`。不能只要优点不要代价。

### 类比

把异步想成**等快递**：

- `CompletableFuture` 像**留一串"到了之后依次打电话通知我"的口头委托**，每步都要交代下一步怎么做，步骤多了就成了绕人的回调链。
- Java 虚拟线程像**干脆雇一个专人从头到尾守着**，他等的时候你把整件事暂存在他手里，他可以转去干别的，回来接着做——你全程写的是一份 uninterrupted 的清单。
- Rust `async/await` 像**把任务写成一张标好"此处等签收"的工序卡**：卡片本身按顺序写、没有委托语句；但"等签收"的标记是**你亲手标上去的 `.await`**，到了这一步就把卡片连同进度交给调度台，等 `Waker`（签收通知）来了再发回来。回调没消失，只是从"你写一堆电话"变成了"调度台按卡片上的标记自动回叫"。

一句话记忆：**Rust 把回调下沉到 `Waker`，用「显式 `.await` + 零成本状态机 + 编译期安全」换来无回调地狱的高性能异步；Java 虚拟线程走的是"连异步都藏起来"的另一条路线——两者是取舍，不是单向碾压。**

---

> 后续问题继续往下追加，保持相同结构：问题代码 → 结论 → 图（如有）→ 分阶段理解 → 实测 → 规则 → 易混点 → 类比。
