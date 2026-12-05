# RabbitMQ 同步调用实战：一次 sendAndReceive 的完整解剖

> 配套工程：`D:\code\workspace\rabbitmq-rpc-demo`
> 技术栈：Spring Boot **4.1.2** / JDK **25** / Spring AMQP **4.1.2** / RabbitMQ Java Client **5.31.0** / RabbitMQ **4.4**
> 关联文档：`RabbitMQ.md`（broker 内部机制）、`MQ选型对比.md`（三种 MQ 的取舍）

---

## 如何读这份文档

这份文档只回答一个问题：**在 RabbitMQ 上做同步调用，到底发生了什么？**

它不重复 `RabbitMQ.md` 里讲过的存储、集群、流控，而是沿着一条 RPC 消息的路径向下钻：从 Controller 的一行调用，到 `RabbitTemplate` 的内部状态机，到 AMQP 0-9-1 的三个帧，到 broker 如何把 `reply_to` 改写成连接私有的伪队列，再到被调方的返回值如何变成一条回复。

阅读建议：

1. **想快速判断"能不能用"**：读 1.1~1.3 与 7.4~7.7，约十分钟。
2. **想照着写代码**：读第二章（工程）与第三章（调用方调用栈），代码可直接跑。
3. **想搞懂 Direct Reply-To 为什么快**：读第五章。`rabbit_volatile_queue` 是 4.x 的关键实现。
4. **要上生产**：读第七章，尤其是 7.2 的四类失败与 7.5 的容量估算。

### 证据约定

全文用 `文件:行号` 标注结论出处，分两类：

| 标记 | 含义 |
|---|---|
| **实测** | 在本机跑出来的结果，原始输出见附录 C |
| **源码** | 在具体版本源码里定位到的行，附录 A 汇总 |

四个源码基线：

| 组件 | 版本 | 位置 |
|---|---|---|
| Spring AMQP | 4.1.2 | 解压自 `spring-rabbit-4.1.2-sources.jar` |
| RabbitMQ Java Client | 5.31.0 | 解压自 `amqp-client-5.31.0-sources.jar` |
| RabbitMQ Broker | master 快照（4.4 之后） | `D:\tmp\rabbitmq-src` |
| Spring Boot | 4.1.2 | 自动配置模块 `spring-boot-amqp` |

### 验证范围（重要）

本次端到端链路**已真实跑通**：Docker 起 RabbitMQ 4.4，两个 Spring Boot 进程，四种模式各 200 次调用，另有超时、异常两条失败路径。所有延迟数字都来自 `/api/stats`（应用内计时），不是估算。

后来又补了一个只用经典 `sendAndReceive` / `convertSendAndReceive` 的调用方（`rpc-client-classic`，四种模式各 200 次），单独放在附录 D。

附录 E 把 3.9 节的等待过程抽象成一个通用并发模式（**异步转同步**），配一个三十行的最小实现，已在本机编译并运行通过。

但有两处没有验证，文中会标出：

- **集群/多节点**：只跑了单节点，`quorum` 队列与网络分区未涉及（那是 `RabbitMQ.md` 的范畴）。
- **万级并发**：并发只做了 20，未做压测级别的负载。

---

## 第一章 总览

### 1.1 一句话定位：MQ 上没有"调用"，只有两条消息

HTTP 的调用是双向的、有连接的、有状态码的：服务端处理失败，客户端立刻收到 500。

RabbitMQ 的 RPC 不是。AMQP 0-9-1 模型里只有单向的 `basic.publish` 和单向的 `basic.deliver`。所谓"同步调用"，是调用方在应用层**自己拼出来的假象**：

```
调用方                                              被调方
  │                                                   │
  ├─ publish(请求, reply_to=我的地址, correlation_id=X) ──► 队列
  │                                                   ├─ deliver → 处理
  │  ← 线程阻塞在这个 channel 上等 ─┐                  │
  │                                │                  ├─ publish(回复, correlation_id=X)
  │  ← deliver(回复, correlation_id=X) ◄───────────────┘     → reply_to 地址
  │  唤醒，按 X 找到等待者
```

这条链路里没有任何"调用栈"跨进程传递。所以同步调用需要四个组件，缺一不可：

| 组件 | 作用 | AMQP 里的载体 |
|---|---|---|
| 请求地址 | 请求发给谁 | exchange + routing key（本例用默认交换机 + 队列名） |
| 回复地址 | 回复发到哪 | `reply_to` 属性 |
| 关联 ID | 这条回复属于哪个请求 | `correlation_id` 属性 |
| 超时 | 等多久放弃 | 客户端本地计时，协议里没有 |

**协议本身不提供超时，也不提供"失败"语义。** 第七章会看到，这一条决定了 RPC over MQ 的全部边界。

### 1.2 四种形态，同一套协议

工程里实现了四种形态，用同一个 broker、同一套 `reply_to` + `correlation_id`，差别只在"谁来消费回复"：

| 模式 | `reply_to` 的值 | 谁在消费回复 | 每次调用的额外开销 |
|---|---|---|---|
| `direct` | `amq.rabbitmq.reply-to` | Spring 共享回复容器，channel 复用 | 0 次声明、0 次取消 |
| `temp` | `amq.rabbitmq.reply-to` | 本次调用临时创建的消费者 | `basic.consume` + `basic.cancel` 各一次 |
| `fixed` | 命名队列 `rpc.quote.reply.client-a` | 常驻监听容器 | 0（但要自己保证队列唯一） |
| `raw` | `amq.rabbitmq.reply-to` | 手写 `Channel.basicConsume` | 0（手工管理生命周期） |

`direct` 与 `temp` 的差别不在协议，而在 Spring 的 `useDirectReplyToContainer` 开关：

- 打开（默认）：从**已订阅好伪队列的 channel 池**借一个，用完归还（`RabbitTemplate.java:1989`）。
- 关闭：每次调用现订阅、现取消（`RabbitTemplate.java:1904`，`channel.basicConsume(replyTo, true, ...)` 在 1953 行）。

本章与第三章讲的入口是 `convertSendAndReceiveAsType`。如果用的是更常见的 `convertSendAndReceive(routingKey, object)`（传对象、收 `Object`），回复是怎么反序列化的见附录 D。

### 1.3 端到端时序（`direct` 模式）

```
Client 进程                          Broker                           Server 进程
─────────────                        ──────                           ────────────
① POST /api/quote
② converter.toMessage()
   body=JSON, content-type,
   __TypeId__=QuoteRequest
③ evaluateFastReplyTo()（每模板一次）
   queue.declare(passive,
   amq.rabbitmq.reply-to) ────────► ④ 该名字被视为「已存在的 volatile 队列」
   ◄───────────────────────────────   返回 declare_ok(0 消息, 1 消费者)
⑤ 从回复容器借一个已订阅的 channel
⑥ 设置 reply_to / correlation_id
⑦ basic.publish（METHOD+HEADER+BODY 三帧） ──► ⑧ override_reply_to()
                                                   reply_to := amq.rabbitmq.reply-to.<guid>
                                                ⑨ 路由到 rpc.quote.request
                                                ⑩ deliver ────────────────► ⑪ 反序列化
                                                                            ⑫ 业务处理
                                                                            ⑬ 返回值转 Message
                                                                               correlation_id 原样复制
                                                ⑭ 路由到伪队列 ◄──────────── ⑭ publish(回复)
⑮ deliver(回复) ◄───────────────────┘
⑯ onMessage: 按 correlation_id 找到 pendingReply → 唤醒
⑰ 反序列化 → HTTP 200
```

> ③ 处的探测值得注意：它**不是**在检查"队列存不存在"，而是在检查"broker 认不认这个名字"。`rabbit_volatile_queue:declare/2` 对基名直接返回 `{existing, Q}`（`rabbit_volatile_queue.erl:146-150`），所以探测在 3.4+ 的 broker 上总是成功。早期文章说"探测会 404 所以降级"，在 4.x 已经不成立。

### 1.4 关键问题映射

| 问题 | 章节 | 结论 |
|---|---|---|
| 回复地址是谁生成的？ | 3.4 / 5.3 | 客户端只写约定的字面量，broker 改写成连接私有地址 |
| 回复会落盘吗？ | 5.5 | 不会。`rabbit_volatile_queue`：不存元数据、不缓冲、无信用即丢 |
| 为什么 Spring 有时用临时队列？ | 3.4 / 3.6 | 只有 broker 不支持 fast reply（3.4 之前）或探测失败才降级 |
| 超时了会抛异常吗？ | 3.8 | 不会。返回 `null`，异常要自己造 |
| 服务端抛异常，客户端收到什么？ | 6.5 | 什么都收不到，等到超时（**实测**：504） |
| 多线程并发调用可以吗？ | 3.5 / 7.5 | 可以，但一个请求占一个线程，容量 = 线程数 ÷ 平均耗时 |
| 消息会重复吗？ | 7.2 | 会。at-least-once，回复也可能重复 |
| 该不该替代 gRPC？ | 7.6 | 大多数情况不该；只有"只有 MQ 通道"或"必须经 broker 排队"时才用 |

### 1.5 版本演进：Direct Reply-To 的三代实现

| 阶段 | 实现方式 | 关键限制 |
|---|---|---|
| 3.4 之前 | 每次调用声明临时队列，或固定回复队列 | 每次多 2~3 次往返（**实测** p50 约为 Direct Reply-To 的 2.6 倍，附录 D.4） |
| 3.4 ~ 3.x | channel 级特判：`basic.consume` 伪队列，`reply_to` 被改写 | 逻辑散在 `rabbit_channel` 里，复用不了队列的投递与信用机制 |
| 4.x（本文） | 伪队列变成真正的队列类型 `rabbit_volatile_queue` | 复用统一投递路径；语义显式化为"at-most-once、不缓冲" |

这解释了一个常见困惑：为什么 4.x 之后 `rabbitmqctl list_queues` 仍看不到 `amq.rabbitmq.reply-to`——它不是持久化实体，是**队列类型的一个临时实例**，元数据不落库（`rabbit_volatile_queue.erl:9`）。**实测**确认：`list_queues` 与 `list_consumers` 里都没有它（附录 C.4）。

### 1.6 章节地图

```
第二章 工程结构        —— 四个模块、依赖方向、装配
第三章 调用方调用栈    —— convertSendAndReceiveAsType 到阻塞等待，四路分派
第四章 协议层          —— 三个帧、属性表、frame_max 分片
第五章 Broker 侧       —— reply_to 改写、volatile queue、投递语义   ★ 核心
第六章 被调方          —— 返回值如何变成回复、异常如何变成静默
第七章 语义与边界      —— 四类失败、幂等、线程模型、与 gRPC 对比（含实测）
第八章 结论            —— 参数基线、落地纪律
附录 A 证据索引        —— 结论 → 文件:行号
附录 B 复现步骤
附录 C 本机实测输出
附录 D 经典写法        —— 只用 sendAndReceive / convertSendAndReceive，回复类型从哪来
附录 E 模式提炼        —— 异步转同步：三个部件、两条线程、代价与纪律
```

---

## 第二章 工程结构

### 2.1 模块划分

```
rabbitmq-rpc-demo/
├── pom.xml                 Boot 4.1.2 parent，Java 25
├── compose.yaml            rabbitmq:4.4-management，只绑 127.0.0.1
├── rpc-contract/           两个 record + 四个名字常量，零依赖
├── rpc-server/             被调方，8081
├── rpc-client/             调用方，8080
├── rpc-client-classic/     经典写法的调用方，8082（附录 D）
├── scripts/smoke.sh        一次跑完四种模式 + 两条失败路径
└── postman/                接口集合
```

依赖方向是单向的：`client → contract`、`server → contract`，两边互不依赖。这是同步调用能成立的前提——**契约必须独立于实现**，否则"同步"只是把方法调用换了个传输层。

### 2.2 契约为什么零依赖

`rpc-contract` 里只有：

```java
public record QuoteRequest(String sku, int quantity, Long delayMs) { ... }
public record QuoteResponse(String sku, int quantity, BigDecimal unitPrice,
                            BigDecimal total, String servedBy, long serviceMs) { ... }
```

两个细节值得说：

- **`delayMs` 用 `Long` 而不是 `long`**。Boot 4 的 Jackson 3 默认开启 `FAIL_ON_NULL_FOR_PRIMITIVES`，JSON 里缺这个字段会直接 400。这是升级 Boot 4 时真实踩到的坑（**实测**：附录 C.1 的第一次 400）。
- **`servedBy` 带线程名**。响应里能看出是哪个容器的哪个线程处理的，排障时比 traceId 更直接（**实测**：`server-25416/RabbitListenerEndpointContainer#0-2`）。

### 2.3 被调方装配

```java
@Bean Queue quoteRequestQueue() {
    return QueueBuilder.durable(RpcNames.REQUEST_QUEUE)
            .deadLetterExchange("")                                    // 默认交换机
            .deadLetterRoutingKey(RpcNames.REQUEST_QUEUE + ".dlq")
            .build();
}

@Bean JacksonJsonMessageConverter jsonMessageConverter() {
    return new JacksonJsonMessageConverter();
}
```

三个设计点：

1. **队列持久化 + 死信兜底**。业务异常被拒绝时不至于静默丢消息，而是进 `rpc.quote.request.dlq`（**实测**：3 条 FAIL 请求全在 DLQ 里）。
2. **转换器只声明一个 Bean**。Boot 会把它同时装配给 `RabbitTemplate` 与监听容器工厂，两边序列化格式天然一致。
3. **`default-requeue-rejected: false`**。默认是 `true`，业务异常会把消息无限重回队列，形成毒消息风暴。这一条在 6.5 展开。

### 2.4 调用方装配

三个 `RabbitTemplate` + 一个监听容器，全部手工构建（因为一旦声明了任意 `RabbitTemplate`，Boot 的 `@ConditionalOnMissingBean` 自动配置就会退让）：

```java
RabbitTemplate directReplyToTemplate(...)   // 默认，走共享回复容器
RabbitTemplate tempConsumerTemplate(...)    // setUseDirectReplyToContainer(false)
RabbitTemplate fixedReplyTemplate(...)      // setReplyAddress("rpc.quote.reply.client-a")
SimpleMessageListenerContainer fixedReplyListenerContainer(...)  // 监听固定回复队列
```

两个 4.x 才有的写法：

- `setReplyAddress(String)` 取代了 `setReplyQueue(Queue)`（`RabbitTemplate.java:418`）。传纯队列名走默认交换机，传 `exchange/routingKey` 走显式交换机。
- 固定回复队列的模板**必须自己作为容器的 `MessageListener`**。`doSendAndReceiveWithFixed` 会断言 `isListener`（`RabbitTemplate.java:1982`），而 `isListener` 只在容器启动调用 `expectedQueueNames()` 时置位（`RabbitTemplate.java:903`）。

### 2.5 运行

```bash
docker compose up -d            # broker，等 (healthy)
mvn -q -DskipTests package
java -jar rpc-server/target/rpc-server-1.0.0.jar
java -jar rpc-client/target/rpc-client-1.0.0.jar
bash scripts/smoke.sh

java -jar rpc-client-classic/target/rpc-client-classic-1.0.0.jar          # 经典写法，附录 D
BASE=http://127.0.0.1:8082 MODES="convert message fixed temp_queue" \
  FAIL_MODE=convert bash scripts/smoke.sh
```

**实测**启动耗时：broker 健康 6 秒，被调方 1.9 秒，调用方 1.9 秒。

### 本章小结

- 契约独立成模块，是"方法调用"能换成"消息"而不失控的前提。
- 被调方只有两件事：声明一个带死信的持久队列、提供一个能序列化的转换器。**它不知道自己在被同步调用**——这正是 MQ 解耦的价值。
- 调用方的复杂度全在三个模板的差异上：共享容器、临时消费者、固定队列。差异不在协议，在谁消费回复。

---

## 第三章 调用方：一次 sendAndReceive 的完整调用栈

### 3.1 入口只有一行

```java
QuoteResponse reply = template.convertSendAndReceiveAsType(
        "", RpcNames.REQUEST_QUEUE, request, QUOTE_TYPE);
```

`""` 是默认交换机，`rpc.quote.request` 既是 routing key 也是队列名——默认交换机按队列名直投，所以 RPC 不需要额外的 exchange 拓扑。`QUOTE_TYPE` 是 `ParameterizedTypeReference<QuoteResponse>`，用来在反序列化时提供类型（4.x 的 Jackson 转换器**只认这个类型做 hint**，传 `Class` 会被忽略，见 5.6 的踩坑记录）。

这一行往下有 6 层，逐层拆。

### 3.2 先变成 Message

`convertSendAndReceiveAsType` 先做 `convertMessageIfNecessary`：

```java
protected Message convertMessageIfNecessary(final Object object) {
    if (object instanceof Message msg) return msg;
    return getMessageConverter().toMessage(object, new MessageProperties());
}
```

产出的 Message 有三个关键属性：

| 属性 | 值 | 作用 |
|---|---|---|
| `content_type` | `application/json` | 被调方据此选转换器 |
| `__TypeId__`（header） | `com.example.rabbitmq.rpc.contract.QuoteRequest` | 类型提示；本例两边都用方法签名推断类型，实际不依赖它 |
| body | UTF-8 JSON | 真正的负载 |

`__TypeId__` 是一把双刃剑：方便，但要求消费端信任生产端的类名。Spring AMQP 的 `DefaultJacksonJavaTypeMapper` 有 trusted packages 限制，跨团队时建议改成"只用方法签名推断"（`TypePrecedence.INFERRED`），本例就是这条路。

### 3.3 三路分派

```java
protected Message doSendAndReceive(String exchange, String routingKey,
        Message message, CorrelationData correlationData) {          // 1878

    if (!this.evaluatedFastReplyTo) { evaluateFastReplyTo(); }       // 1882

    if (this.usingFastReplyTo && this.useDirectReplyToContainer) {
        return doSendAndReceiveWithDirect(...);                      // 1990  ← 模式一
    }
    else if (this.replyAddress == null || this.usingFastReplyTo) {
        return doSendAndReceiveWithTemporary(...);                   // 1904  ← 模式二
    }
    else {
        return doSendAndReceiveWithFixed(...);                       // 1979  ← 模式三
    }
}
```

三条分支对应三种"回复怎么收"，判定条件只有两个布尔量：`usingFastReplyTo`（broker 支不支持）与 `useDirectReplyToContainer`（你用不用共享容器）。

### 3.4 探测：evaluateFastReplyTo

```java
if (this.replyAddress == null || Address.AMQ_RABBITMQ_REPLY_TO.equals(this.replyAddress)) {
    try {
        return execute(channel -> {
            channel.queueDeclarePassive(Address.AMQ_RABBITMQ_REPLY_TO);   // 1068
            return true;
        });
    }
    catch (AmqpConnectException | AmqpIOException ex) { ... }
}
```

这一步只在第一次调用时做一次（`evaluatedFastReplyTo` 标记），结果缓存在字段里。

它发的是一个 `queue.declare(passive=true, queue="amq.rabbitmq.reply-to")`。broker 侧的处理在 `rabbit_channel.erl:2585`：

```erlang
handle_method(#'queue.declare'{queue = <<"amq.rabbitmq.reply-to", _/binary>> = QueueNameBin0}, ...) ->
    Q = rabbit_volatile_queue:new(QueueName),
    case rabbit_queue_type:declare(Q, node()) of
        {existing, _} -> {ok, QueueName, 0, 1};      % 消息数 0，消费者数 1
        {absent, _, _} -> rabbit_amqqueue:not_found(QueueName)
    end;
```

而 `rabbit_volatile_queue:declare/2` 对基名是硬编码返回 `{existing, Q}`（`rabbit_volatile_queue.erl:146-150`）。所以：

- **在 3.4+ 的 broker 上，探测永远成功**，`usingFastReplyTo = true`；
- 返回的 `consumer_count = 1` 是假的——即使当前 channel 还没订阅，broker 也这么报（注释里写了"如果它存在，按定义就有一个消费者"）。

这解释了为什么 4.x 上`direct` 模式是默认路径：不是"优先尝试"，是**几乎必然成立**。

### 3.5 模式一：借用共享容器

```java
private Message doSendAndReceiveWithDirect(...) {                    // 1989
    DirectReplyToMessageListenerContainer container =
            this.directReplyToContainers.get(connectionFactory);
    if (container == null) container = createReplyToContainer(connectionFactory);
    ChannelHolder channelHolder = container.getChannelHolder();       // 借用
    try {
        Channel channel = channelHolder.getChannel();
        return doSendAndReceiveAsListener(exchange, routingKey, message,
                correlationData, channel, this.useChannelForCorrelation);
    }
    finally {
        container.releaseConsumerFor(channelHolder, cancelConsumer, ...);  // 归还
    }
}
```

容器本身很克制（`DirectReplyToMessageListenerContainer.java:48-53`）：

```java
super.setQueueNames(Address.AMQ_RABBITMQ_REPLY_TO);
setAcknowledgeMode(AcknowledgeMode.NONE);   // 必须 autoAck，见 5.1
super.setConsumersPerQueue(0);              // 初始 0 个消费者，按需加
```

`getChannelHolder()`（156 行起）是一个循环借用：遍历已有 consumer，找一个 channel 还开着、且没被别人占用的；找不到就 `setConsumersPerQueue(count+1)` 新建一个。借出时记一个 `consumerEpoch`，归还时校验 epoch，防止"超时后归还"把别人正在用的 channel 释放掉。

**实测证据**（附录 C.3）：50 次 `direct` 调用，服务端只看到 **1 个**伪队列名
`amq.rabbitmq.reply-to.g1h2...BTc...TOPP3WZBRUeT1b1lw5YWIw==`——channel 被复用了 50 次，伪队列也就只有一个。

### 3.6 模式二：每次现订阅

`setUseDirectReplyToContainer(false)` 后走另一条路（`RabbitTemplate.java:1904`），关键三行：

```java
channel.basicConsume(replyTo, true, consumerTag, this.noLocalReplyConsumer, true, null, consumer);  // 1955
...
reply = exchangeMessages(...);
finally { cancelConsumerQuietly(channel, consumer); }                                             // 1964
```

注意第二个参数是 `true`（autoAck）——Direct Reply-To 的硬性要求，5.1 会讲为什么。

还有一个容易被忽略的细节：这条路**根本不设 correlationId**。

```java
String messageTag = UUID.randomUUID().toString();   // 只用作本地 replyHolder 的 key
this.replyHolder.putIfAbsent(messageTag, pendingReply);
...
message.getMessageProperties().setReplyTo(replyTo);  // 只设 reply_to
```

因为它一次调用独占一个消费者，收到的第一条消息必然是自己的回复，不需要关联 ID。

**实测证据**：受控实验里 200 次请求中有 50 次 `correlationId=null`，正好是 `temp` 模式的 50 次（附录 C.3 原始日志）。

代价也很直接：每次调用多一次 `basic.consume`（等 `consume_ok`）和一次 `basic.cancel`（等 `cancel_ok`），外加 broker 侧创建一个 volatile 队列。**实测** p50 从 5.56ms 涨到 7.11ms（+1.5ms，+28%）。

### 3.7 模式三：固定回复队列

```java
protected Message doSendAndReceiveWithFixed(...) {                   // 1979
    Assert.state(this.isListener, () -> "RabbitTemplate is not configured as MessageListener ...");
    return execute(channel -> doSendAndReceiveAsListener(..., channel, false));
}
```

回复发到 `rpc.quote.reply.client-a`，由 `SimpleMessageListenerContainer` 消费，回调到 `RabbitTemplate.onMessage`（2683）：

```java
Object messageTag = message.getMessageProperties().getCorrelationId();
PendingReply pendingReply = this.replyHolder.get(messageTag);
if (pendingReply == null) {
    logger.warn("Reply received after timeout for " + messageTag);    // 2705
    throw new AmqpRejectAndDontRequeueException("Reply received after timeout");
}
pendingReply.reply(message);
```

这条路完全靠 `correlationId` 分发，所以**回复队列不能多实例共用**——A 实例会捞到 B 实例的回复（而且它拿不到对应的 `pendingReply`，只能丢弃并打一条 warn）。生产上必须拼实例名，或用 3.5 的 Direct Reply-To。

**实测**：`fixed` 的 p50 是 5.07ms，四种模式里最低（少一层回复容器的借用/归还逻辑）。

### 3.8 等待：PendingReply 与 null

三种模式最后都汇聚到 `exchangeMessages`（2131）：

```java
doSend(channel, exchange, routingKey, message, mandatory, correlationData);
reply = this.replyTimeout < 0
        ? pendingReply.get()
        : pendingReply.get(this.replyTimeout, TimeUnit.MILLISECONDS);   // 2141
if (reply == null) { replyTimedOut(message.getMessageProperties().getCorrelationId()); }
return reply;
```

`PendingReply.get(timeout)` 的实现（2811）：

```java
try {
    return this.future.get(timeout, unit);       // CompletableFuture
}
catch (ExecutionException e) { throw RabbitExceptionTranslator.convertRabbitAccessException(e.getCause()); }
catch (TimeoutException e) { return null; }      // ← 超时返回 null，不抛
```

**超时返回 `null` 是设计，不是疏漏。** 默认超时 5000ms（`RabbitTemplate.java:170`），本例配成 800ms（`demo.rpc.reply-timeout`）。

工程里的处理（`QuoteRpcService`）：

```java
QuoteResponse reply = template.convertSendAndReceiveAsType("", RpcNames.REQUEST_QUEUE, request, QUOTE_TYPE);
if (reply == null) {
    throw new RpcTimeoutException(mode.id(), properties.replyTimeout().toMillis());  // → 504
}
```

为什么要自己造异常：`null` 无法区分"服务端没收到"、"服务端收到了但没回"、"回复在路上丢了"。这个语义空洞是第七章的主题。

### 3.9 回复怎么落到等待者手里

`doSendAndReceiveAsListener`（2053）在发消息前做了三件事：

```java
this.replyHolder.put(messageTag, pendingReply);        // 1. 登记等待者
message.getMessageProperties().setReplyTo(this.replyAddress);   // 2. 设回复地址
message.getMessageProperties().setCorrelationId(messageTag);    // 3. 设关联 ID
```

回复到达时，走的是 `RabbitTemplate.onMessage(Message, Channel)`（2683）：按 `correlationId` 从 `replyHolder` 取出 `pendingReply`，`reply()` 一下，`CompletableFuture` 完成，阻塞线程被唤醒。

同一条 channel 上并发的多个调用不会串——因为 `replyHolder` 是 `ConcurrentHashMap`，key 是每次调用唯一的 UUID。

把这段"登记 → 阻塞 → 另一线程按 ID 完成"抽出来，就是一个通用的并发模式（**异步转同步**），连同关键代码展开在附录 E。

### 3.10 本章小结

- 调用方只有一行 API，但内部有**三套回复收集机制**：共享容器的 channel 池、每次调用的临时消费者、固定队列 + `onMessage` 分发。
- 三种机制的协议差异只有一处：**回复地址是谁、由谁消费**。协议层完全一样。
- 超时是**本地计时**，超时后返回 `null`。这是 RPC over MQ 所有麻烦的源头。
- **实测**：`fixed` 5.07ms < `direct` 5.56ms < `raw` 6.06ms < `temp` 7.11ms（p50，各 201 样本）。`temp` 贵在每次两次额外往返，`direct` 贵在 channel 池的借用/归还。

---

## 第四章 协议层：一条请求在线上是什么样子

### 4.1 三个帧

`basic.publish` 在客户端最终落到 `AMQCommand.transmit`（`AMQCommand.java:124`）：

```java
Method m = this.assembler.getMethod();
if (m.hasContent()) {
    ByteBuffer body = this.assembler.getByteBufferBody();
    int bodySize = body == null ? 0 : body.remaining();
    Frame headerFrame = this.assembler.getContentHeader().toFrame(channelNumber, bodySize);

    int frameMax = connection.getFrameMax();
    int bodyPayloadMax = cappedFrameMax ? frameMax - EMPTY_FRAME_SIZE : bodySize;

    connection.writeFrame(m.toFrame(channelNumber));      // ① METHOD
    connection.writeFrame(headerFrame);                   // ② HEADER
    for (int offset = 0; offset < bodySize; offset += bodyPayloadMax) {
        connection.writeFrame(Frame.fromBodyFragment(...));  // ③ BODY（可能多帧）
    }
}
```

一条 `basic.publish` 至少三个帧：METHOD（发到哪）、HEADER（属性 + 总长度）、BODY（内容，可能被 `frame_max` 切开）。

### 4.2 帧的二进制结构

每个帧都是：

```
+--------+-------------+----------+---------------+--------+
| type   | channel     | size     | payload       | 0xCE   |
| 1 byte | 2 bytes     | 4 bytes  | size bytes    | 1 byte |
+--------+-------------+----------+---------------+--------+
```

帧类型（`AMQP.java:42-47`）：`1=METHOD`、`2=HEADER`、`3=BODY`、`8=HEARTBEAT`，结束符固定 `206`（0xCE）。结束符不是冗余——它是防粘包的边界标记，读错了就直接 `frame_error` 断连。

`channel` 字段是关键：**同一个 TCP 连接上可以复用多个 channel**，每个 channel 独立编号。这就是为什么"阻塞等待回复"不会堵住整个连接——阻塞的是应用线程，不是 socket。

### 4.3 METHOD 帧：basic.publish 的参数

payload 是 `class-id(2) + method-id(2) + 参数`。`basic.publish` 是 class 60 / method 40，参数只有四个：

```
reserved-1(2 bytes, 固定 0)
exchange(shortstr)        ← 本例是 ""（默认交换机）
routing-key(shortstr)     ← "rpc.quote.request"
mandatory(1 bit)          ← 投不到队列是否退回
immediate(1 bit)          ← 已废弃，RabbitMQ 不支持
```

### 4.4 HEADER 帧：14 个属性，RPC 只用 4 个

content header 的 payload 是 `class-id(2) + weight(2) + body-size(8) + property-flags(2) + 属性列表`。

AMQP 0-9-1 的 basic 属性共 14 个：`content-type`、`content-encoding`、`headers`、`delivery-mode`、`priority`、`correlation-id`、`reply-to`、`expiration`、`message-id`、`timestamp`、`type`、`user-id`、`app-id`、`cluster-id`。

一条 RPC 请求只用到其中四个：

| 属性 | 本例取值 | 缺了会怎样 |
|---|---|---|
| `content-type` | `application/json` | 转换器可能拒绝转换（`AbstractJacksonMessageConverter.java:267`） |
| `delivery-mode` | 1（transient） | 默认 1；设 2 会让**请求**落盘，与 RPC 语义不符 |
| `reply-to` | `amq.rabbitmq.reply-to` | 被调方不知道往哪回，直接抛 `AmqpException`（6.4） |
| `correlation-id` | UUID | `fixed` 模式收不到回复；`direct`/`temp` 靠本地容器，不受影响 |

**注意 `delivery-mode` 与"回复不落盘"是两件事**：请求消息发到 `rpc.quote.request` 这个持久队列，本身是持久化投递（除非队列是 transient）；而**回复**走 volatile 队列，永远不落盘。这点常被混淆。

### 4.5 frame_max 与分片

客户端按 `frame_max - EMPTY_FRAME_SIZE` 切 BODY。RabbitMQ 4.x 默认 `frame_max = 131072`（128 KiB），`EMPTY_FRAME_SIZE` 是 8 字节（7 字节帧头 + 1 字节结束符）。

一条 300 KB 的消息会被切成 3 个 BODY 帧。后果：

- 一条大消息会占住 channel 的写路径，**同 channel 上的其他帧要排队**；
- 接收端必须把多个 BODY 帧拼回完整消息再交给转换器。

所以 RPC 报文要小。本例的 `QuoteResponse` 约 200 字节，一帧装得下。

### 4.6 回复在线上是什么

被调方的回复是另一个完整的 `basic.publish`：exchange `""`、routing key 是 `reply_to` 的值（`amq.rabbitmq.reply-to.<guid>`），属性里带原样的 `correlation-id`。

调用方收到的是 `basic.deliver`，它的 METHOD 帧参数是：

```
consumer-tag(shortstr)     ← 订阅伪队列时 broker 分配的 tag
delivery-tag(longlong)     ← 本 channel 内的递增序号
redelivered(1 bit)
exchange(shortstr)         ← 回复通常是 ""
routing-key(shortstr)      ← 回复时是伪队列名
```

后面紧跟 HEADER + BODY，和请求同构。

### 4.7 本章小结

- 一条 RPC 在线上是**两个完整的 publish/deliver 循环**，每个循环三个帧。
- 协议层没有任何"RPC"概念，只有属性和路由。`reply_to` 与 `correlation_id` 是纯约定。
- 帧的 `channel` 字段让同一连接可以并发多路复用，这是"同步调用不堵连接"的底层原因。
- `frame_max` 决定大消息要分片，RPC 报文应保持在一帧内。

---

## 第五章 Broker 侧：reply_to 是怎么被改写的

这是全文最核心的一章。Direct Reply-To 之所以"快"，不是因为省了网络往返（其实没有），而是因为**省掉了队列的创建、绑定、删除与持久化**。

### 5.1 订阅伪队列的三个前置条件

`rabbit_channel.erl:1426` 有一条专门的子句，只有队列名**精确等于** `amq.rabbitmq.reply-to` 才会命中：

```erlang
handle_method(#'basic.consume'{queue = <<"amq.rabbitmq.reply-to">>,
                               consumer_tag = CTag0,
                               no_ack = NoAck,
                               nowait = NoWait,
                               arguments = Args},
              _, State = #ch{direct_reply = DirectReply0, ...}) ->
```

命中之后还要过三关：

| 条件 | 违反时的错误 | 源码 |
|---|---|---|
| 必须 `no_ack = true` | `precondition_failed: reply consumer cannot acknowledge` | 1476 |
| 一个 channel 只能有一个回复消费者 | `precondition_failed: reply consumer already set` | 1479 |
| 只有创建它的 channel 能消费 | `precondition_failed: only creator channel may consume` | `rabbit_volatile_queue.erl:138` |

第一条最容易被误解。`no_ack=true` 意味着 **autoAck**：消息一投递就视为已确认，broker 不保存"未确认"状态。这正是"回复不落盘、丢了就丢了"的语义基础——如果允许手动 ack，就必须记住哪些回复还没被确认，也就必须持久化。

第三条解释了为什么 Spring 的临时消费者模式**必须在同一个 channel 上** publish 和 consume（3.6 的 1955 行）。

### 5.2 伪队列名是怎么来的

命中子句后，broker 现场生成一个队列名（`rabbit_channel.erl:1452`）：

```erlang
QNameBin = rabbit_volatile_queue:new_name(),
Q = rabbit_volatile_queue:new(QName),
```

`new_name/0` 生成的是 `amq.rabbitmq.reply-to.<base64>`，其中 base64 部分是 broker 内部的引用编码（含节点名与 channel 的 pid）。

**实测**（附录 C.3）：同一个 channel 上 50 次调用，服务端看到的 `reply_to` 完全一致：

```
amq.rabbitmq.reply-to.g1h2AA5yZXBseUAyNDkzMzEyMQAABTcAAAAAaxOObg==.TOPP3WZBRUeT1b1lw5YWIw==
```

而另外 100 次调用（`temp` + `raw`）产生了 **100 个不同的名字**。这不是偶然，是三种模式的直接指纹：

| 模式 | 50 次调用产生的伪队列名数量 | 原因 |
|---|---|---|
| `direct` | 1 | 复用同一个 channel 的消费者 |
| `temp` | 50 | 每次 `basic.consume` 都新建一个 volatile 队列 |
| `raw` | 50 | 每次新建连接 + channel |
| `fixed` | 0 | 用的是命名队列 |

### 5.3 queue.declare 的特殊处理

`rabbit_channel.erl:2585`：

```erlang
%% Note that all declares to these are effectively passive. If it
%% exists it by definition has one consumer.
handle_method(#'queue.declare'{queue = <<"amq.rabbitmq.reply-to", _/binary>> = QueueNameBin0}, ...) ->
    Q = rabbit_volatile_queue:new(QueueName),
    case rabbit_queue_type:declare(Q, node()) of
        {existing, _} -> {ok, QueueName, 0, 1};      % 0 条消息，1 个消费者
        {absent, _, _} -> rabbit_amqqueue:not_found(QueueName)
    end;
```

两个后果：

1. **任何对 `amq.rabbitmq.reply-to*` 的 declare 都是被动的**，即使 `passive=false` 也不会真的创建。这防止了客户端把它当普通队列用。
2. 返回 `consumer_count = 1` 是"按定义成立"的假设，不是实测值。Spring 的 `evaluateFastReplyTo`（3.4）就是靠这个返回值确认能力，而不是靠"队列存在"。

### 5.4 改写发生在 publish 路径上

调用方发的请求里，`reply_to` 是字面量 `amq.rabbitmq.reply-to`。被调方收到的却是 `amq.rabbitmq.reply-to.<guid>`。改写点在 `rabbit_channel.erl:1324`：

```erlang
DecContent0 = rabbit_binary_parser:ensure_content_decoded(Content),
DecContent = #content{properties = Props} = override_reply_to(DecContent0, State1),
```

`override_reply_to/2`（1208）：

```erlang
override_reply_to(
  C0 = #content{properties = P = #'P_basic'{reply_to = <<"amq.rabbitmq.reply-to">>}},
  #ch{direct_reply = Reply}) ->
    case Reply of
        #direct_reply{queue = QNameBin} ->
            C = C0#content{properties = P#'P_basic'{reply_to = QNameBin}},
            rabbit_binary_generator:clear_encoded_content(C);   % 让内容重新编码
        none ->
            rabbit_misc:protocol_error(precondition_failed,
                                       "fast reply consumer does not exist", [])
    end;
```

三个要点：

- **只改写精确等于 `amq.rabbitmq.reply-to` 的值**，带后缀的名字原样放行（所以被调方如果手动填伪队列名也能工作）。
- 改写后调 `clear_encoded_content`，让消息体在重新编码时带上新属性——这不是"打个标记"，是真的重写 content header。
- 如果 channel 上没有 `direct_reply` 状态（没订阅伪队列就发了带 reply-to 的消息），直接 `precondition_failed` 断 channel。

**实测**：这条改写是"服务端日志里 replyTo 带 guid"的唯一解释，客户端代码里从来没有生成过 guid（附录 C.2）。

### 5.5 volatile queue：不存、不缓、不重投

`rabbit_volatile_queue.erl:8-12` 的模块注释就是完整规格：

```erlang
%% This queue type is volatile:
%% * Queue metadata is not stored in the metadata store.
%% * Messages in this queue are effectively transient and delivered at most once.
%% * Messages are not buffered.
%% * Messages are dropped immediately if consumer ran out of link credit.
```

逐条对应到 RPC 语义：

| 特性 | 对 RPC 的意义 |
|---|---|
| 元数据不落库 | `list_queues`/`list_consumers` 看不到它（**实测**），运维查不到"谁在等回复" |
| 至多一次投递 | 回复丢了就是丢了，客户端只能超时 |
| 不缓冲 | 消费者不在线时消息直接丢弃，不会堆积；RPC 天然要求"调用方在线" |
| 无信用即丢 | 背压在这里表现为"丢回复"，而不是"堵住被调方" |

投递实现极简（`rabbit_volatile_queue.erl:214`）：

```erlang
deliver0(Q, Msg) ->
    QPid = amqqueue:get_pid(Q),
    QName = amqqueue:get_name(Q),
    Request = {queue_event, QName, {deliver, Msg}},
    MFA = {?MODULE, local_cast, [Request]},
    delegate:invoke_no_result(QPid, MFA).
```

`local_cast` + `invoke_no_result`：**发出去就不管结果**。没有落盘、没有确认、没有重试。这就是"回复不落盘"的代码级证据。

### 5.6 一个真实的坑：类型提示只认 ParameterizedTypeReference

第一次实现 `raw` 模式时，反序列化用的是：

```java
// 错误写法
((SmartMessageConverter) converter).fromMessage(replyMessage, QuoteResponse.class);
```

结果（**实测**，附录 C.1）：

```
class java.util.LinkedHashMap cannot be cast to class ...QuoteResponse
```

原因在 `AbstractJacksonMessageConverter.java:260` 的注释：

```java
/**
 * @param conversionHint The conversionHint must be a {@link ParameterizedTypeReference}.
 */
```

传 `Class` 会被当成"没有类型提示"，于是 Jackson 反序列化成 `LinkedHashMap`。改成 `ParameterizedTypeReference<QuoteResponse>` 就好了。

这类坑在 4.x 的 Jackson 3 迁移里很常见：`Jackson2JsonMessageConverter` → `JacksonJsonMessageConverter`、`Class` hint 失效、`FAIL_ON_NULL_FOR_PRIMITIVES` 变严。**升级时不要照抄 3.x 的示例**。

### 5.7 本章小结

- Direct Reply-To 的本质：**把"回复地址"从一个需要声明/绑定/删除的实体，降级成一个 channel 私有的临时对象**。
- 伪队列是 `rabbit_volatile_queue`，四条语义（不存元数据、至多一次、不缓冲、无信用即丢）全部指向"回复是可以丢的"。
- `reply_to` 的改写发生在 broker 的 publish 路径上，客户端不参与；这也是为什么被调方"什么都不用做"就能回复。
- 运维视角的代价：伪队列与它的消费者在管理台/`rabbitmqctl` 里**不可见**（**实测**）。排障时不能靠"看队列"，要看日志与 `list_channels`。

---

## 第六章 被调方：返回值是怎么变成回复的

### 6.1 调用链

```
SimpleMessageListenerContainer 的消费线程
  └─ MessagingMessageListenerAdapter.onMessage(Message, Channel)
       └─ AbstractAdaptableMessageListener.onMessage(...)
            ├─ 反序列化 → QuoteRequest
            ├─ 反射调用 QuoteRequestListener.onRequest(request, message)
            └─ handleResult(result, request, channel)        // 375
                 └─ doHandleResult(...)                      // 480
                      ├─ buildMessage(result, request, channel)
                      ├─ postProcessResponse(request, response)   // 566
                      ├─ getReplyToAddress(request, source, result)  // 595
                      └─ doSend(channel, exchange, routingKey, reply, ...)
```

被调方的代码里**没有任何"发送回复"的语句**。`QuoteRequestListener.onRequest` 只是 `return new QuoteResponse(...)`。

### 6.2 返回值怎么变成 Message

`doHandleResult` 会用容器工厂上配置的 `MessageConverter` 把返回值转成 `Message`，并把请求的 `content-type`、`correlationId` 等上下文带过去。本例两边都是 `JacksonJsonMessageConverter`，所以回复的 body 是一段 JSON，带 `__TypeId__`。

一个约束：**方法返回值不能是 `void`**，否则不会产生回复（`handleResult` 只对有返回类型的方法构造 `InvocationResult`）。返回 `null` 的行为取决于转换器，不要依赖它来表达"不回复"——那是未定义语义。

### 6.3 correlationId 必须原样回去

`AbstractAdaptableMessageListener.java:566`：

```java
protected void postProcessResponse(Message request, Message response) {
    String correlation = request.getMessageProperties().getCorrelationId();
    if (correlation == null) {
        String messageId = request.getMessageProperties().getMessageId();
        if (messageId != null) correlation = messageId;
    }
    response.getMessageProperties().setCorrelationId(correlation);
}
```

逻辑很简单：**请求的 correlationId 是什么，回复就是什么；请求没有就退回 messageId**。

这里有一个只在 `temp` 模式出现的现象：请求的 `correlationId` 是 `null`（3.6），所以回复的也是 `null`。但 `temp` 模式不依赖它（一次调用一个消费者），所以仍然工作正常。**如果换成 `fixed` 模式而请求没有 correlationId，回复就会被 `onMessage` 当成"没有关联头"拒绝**（`RabbitTemplate.java:2699`）。

### 6.4 回复地址从哪来

`getReplyToAddress`（595）：

```java
Address replyTo = request.getMessageProperties().getReplyToAddress();
if (replyTo == null) {
    if (this.responseAddress == null && this.responseExchange != null) { ... }
    if (result.getSendTo() != null) { ... }
    else if (this.responseExpression != null) { ... }
    else if (this.responseAddress == null) {
        throw new AmqpException("Cannot determine ReplyTo message property value: "
                + "Request message does not contain reply-to property, ...");
    }
    ...
}
```

优先级：**请求的 `reply_to` 最高**，其次 `@SendTo` 注解，再次容器上配的默认 response exchange，都没有就抛异常。

`"amq.rabbitmq.reply-to.<guid>"` 这种地址会被解析成"默认交换机 + routing key 是队列名"，所以回复直接用 `basic.publish` 发到默认交换机即可，不需要任何绑定。

### 6.5 异常路径：不回、拒绝、进死信

这是同步调用最反直觉的地方。被调方抛异常时：

1. `doHandleResult` 根本没走到（异常在反射调用时就抛了）；
2. 容器的错误处理器判断该异常是否可重试；
3. `default-requeue-rejected=false` 时，消息被 `basic.reject(requeue=false)`，进死信；
4. **调用方什么都收不到**，只能等到超时。

**实测**（附录 C.5）：

```
POST /api/quote {"sku":"FAIL"}  →  http=504  {"error":"timeout", ...}
GET  /server/stats              →  {"handled":200,"failed":1,...}
rabbitmqctl list_queues         →  rpc.quote.request.dlq  3  0
```

客户端看到的和"服务端根本没收到"完全一样。这是 HTTP 与 MQ-RPC 最大的语义差异：**HTTP 有 5xx，MQ-RPC 只有超时**。

工程里的选择是"让异常走死信 + 让客户端超时"，因为这样最简单、也最接近 MQ 的原生语义。但生产上更好的做法是**把错误当成正常响应返回**：

```java
public QuoteResponse onRequest(QuoteRequest request) {
    try {
        return doBusiness(request);
    } catch (BizException e) {
        return QuoteResponse.error(e.getCode(), e.getMessage());  // 显式错误响应
    }
}
```

代价是契约里要多一个 `errorCode` 字段，好处是调用方能区分"业务失败"与"链路失败"，而且不用等满超时。

### 6.6 本章小结

- 被调方零代码回复：方法返回值就是回复体，`reply_to` 就是目的地。
- `correlationId` 由框架原样复制，是 `direct`/`fixed` 模式能区分并发请求的唯一依据。
- 异常不会变成错误响应，只会变成静默 + 死信 + 调用方超时。要明确错误语义，就返回错误对象，不要抛。
- **`default-requeue-rejected` 必须显式设为 `false`**，否则业务异常会导致无限重投。

---

## 第七章 语义与边界

### 7.1 实测：四种模式到底差多少

环境：Windows 11 + Docker Desktop（WSL2），RabbitMQ 4.4 单节点，broker / server / client 同机，JVM 25 默认 GC，消息体约 200 字节。

每种模式预热 1 次后连续调用 200 次，取应用内计时（`/api/stats`），共 201 个样本，**全部成功、0 超时**：

| 模式 | p50 | p95 | p99 | max |
|---|---|---|---|---|
| `fixed` | **5.07 ms** | 6.75 ms | 8.29 ms | 8.62 ms |
| `direct` | 5.56 ms | 8.89 ms | 16.28 ms | 45.40 ms |
| `raw` | 6.06 ms | 8.23 ms | 13.28 ms | 15.10 ms |
| `temp` | 7.11 ms | 10.48 ms | 18.19 ms | 26.55 ms |

几点解读：

- **`fixed` 最快**，因为省掉了回复容器的借用/归还与 `replyHolder` 的 epoch 校验；它只有一个常驻消费者 + 一次哈希查找。
- **`direct` 的 p99 是 p50 的 3 倍**，抖动来自 channel 池的争用：并发高时 `getChannelHolder()` 的借用循环会新建消费者（`setConsumersPerQueue(count+1)`），冷启动那一下要等 `consume_ok`。
- **`temp` 稳定地慢 1.5~2 ms**，正好是两次额外往返（`consume_ok` + `cancel_ok`）的成本。它 p50 差、p99 也差，说明开销是固定的，不是抖动。
- **`raw` 与 `direct` 基本持平**。这说明 Spring 的封装没有引入可测量的额外延迟——瓶颈在 broker 的两次路由，不在框架。

> 这组数字只在"同机、单节点、无持久化压力"下成立。跨机房时网络 RTT 会主导一切，四种模式的差异（1~2 ms）会被淹没。

### 7.2 四类失败，只有一类能被发现

同步调用最危险的地方不是"失败"，是**失败与成功无法区分**。四类情况：

| # | 情况 | 调用方看到 | 实际发生了什么 | 后果 |
|---|---|---|---|---|
| 1 | 服务端慢，客户端先超时 | 504 | **服务端最终处理成功**，回复被丢弃 | 重复下单/重复扣款 |
| 2 | 回复在 volatile 队列上丢了 | 504 | 服务端成功 | 同上 |
| 3 | 请求重复投递（网络重连、redeliver） | 200（两次） | 服务端执行两次 | 重复副作用 |
| 4 | 请求根本没到队列 | 504 | 什么都没发生 | 业务丢失 |

第 1 类有**实测证据**（附录 C.5）：

```
客户端：POST delayMs=2000 → http=504（800ms 超时）
服务端：{"handled":201, "maxServiceMs":2000}
```

服务端确实处理完了，只是回复到得太晚。客户端如果因为 504 就重试，这一次询价会被执行两次。

第 2 类没有直接观测到（要制造丢包才看得到），但 5.5 的源码已经说明：`local_cast` + `invoke_no_result` + "无信用即丢"，回复没有任何可靠性保证。

所以 **RPC over MQ 在语义上是"至多一次送达 + 至少一次处理"**，调用方必须自己补两件事：

1. **幂等**：请求带业务唯一键（订单号 + 操作类型），服务端用去重表；
2. **对账**：超时后不要盲目重试，先查状态，或走补偿。

### 7.3 幂等键该放哪

本例没做幂等，这是刻意的——加了会让示例变复杂。但生产上最小改动是：

```java
// 调用方
message.getMessageProperties().setMessageId(requestId);   // 业务唯一 ID，不是 UUID
// 服务端
if (dedupRepository.exists(messageId)) return dedupRepository.get(messageId);
```

三个注意点：

- **不要用 `correlationId` 当业务幂等键**。它是 Spring 内部用的（`temp` 模式下甚至为 null），语义是"这次调用"，不是"这笔业务"。
- **`messageId` 要由调用方生成**，不能用 broker 的 `deliveryTag`（重启就乱）。
- **去重表要设 TTL**，否则会无限增长；TTL 应大于"最大重试窗口 + 消息保留期"。

### 7.4 线程模型：一个请求占一个线程

`convertSendAndReceiveAsType` 是**阻塞调用**。它阻塞的是 Tomcat 的工作线程，不是连接。

```
Tomcat 线程池（默认 200）
  ├─ 线程 1 ── 阻塞在 pendingReply.get(800ms) ──► 回复到达，继续
  ├─ 线程 2 ── 阻塞 ...
  └─ 线程 200 ─ 阻塞 ...
```

由此得到一个粗略的容量上限：

```
理论 QPS ≈ 线程数 ÷ 平均阻塞时间
```

- 平均 6 ms、200 线程 → 约 33,000 QPS（乐观，忽略下游）；
- **超时 800 ms、200 线程 → 约 250 QPS**（悲观，所有请求都超时的极端情况）。

这两个数字差了 130 倍。真实系统里，**超时值决定了系统的容量下限**：一旦下游抖动，线程会被 800 ms 而不是 6 ms 占住，容量瞬间掉两个数量级。这就是为什么：

- 同步 RPC 的超时必须**远小于**上游 HTTP 超时（本例 800 ms vs 常见的 3 s）；
- 必须给线程池设上限并配合熔断，否则一个慢下游能拖垮整个 Web 层；
- 高 QPS 场景应该用 `CompletableFuture` + 异步回复（Spring AMQP 的 `AsyncRabbitTemplate`），把线程让出来。

这不是 `RabbitTemplate` 实现得不好，是"阻塞等待异步结果"这个模式与生俱来的代价，见附录 E.7。

**实测**（附录 C.6）：20 个并发请求总耗时 722 ms，平均 36 ms/请求，远高于 p50 的 5.5 ms——并发下每个请求都要新建 HTTP 连接、抢 channel，排队效应立刻显现。这个数字受 curl 进程启动影响，只能定性看。

### 7.5 和 gRPC / HTTP 比，差在哪

| 维度 | MQ 同步调用 | gRPC | HTTP/JSON |
|---|---|---|---|
| 典型 p50（同机） | 5~7 ms（**实测**） | 0.5~2 ms | 1~3 ms |
| 错误语义 | **没有**，只有超时 | status code + trailers | status code |
| 超时 | 本地计时，无法取消服务端 | deadline 可传播、可取消 | 通常只断连接 |
| 负载均衡 | 无（消费者竞争队列） | 成熟（xDS/Resolver） | 靠网关 |
| 重试 | 会重复执行，需幂等 | 可配重试策略 | 同 |
| 背压 | 有（队列积压 + 信用） | 有（HTTP/2 流控） | 弱 |
| 可观测性 | 需自己做（无标准 trace 头） | 拦截器 + OTel 成熟 | 中间件成熟 |
| 耦合 | 低（只依赖队列名） | 中（依赖 proto + 服务发现） | 中 |
| 跨语言 | 好（AMQP 客户端全） | 好 | 极好 |

结论：**除了"必须经过 broker"这个约束，gRPC 在每个维度都更合适。**

### 7.6 什么时候才该用

该用的四种场景（都很具体）：

1. **网络只允许单向 MQ 通道**。比如生产网到办公网只放行 5672，不放行任何 HTTP 端口。
2. **需要 broker 侧排队**。被调方处理能力有限，希望请求在 broker 里排队而不是在调用方线程里堆积——但这时更该用异步。
3. **调用方不能直连被调方**（服务发现不可达、被调方在另一个安全域、被调方是遗留系统只认 MQ）。
4. **需要审计/重放**。请求天然留在了队列/死信里，HTTP 做不到。

不该用的四种：

1. 内部服务间的普通查询/写入 → 用 gRPC。
2. 需要明确错误码与错误详情 → 用 gRPC。
3. 长耗时任务（> 1 s）→ 改异步 + 回调/轮询。
4. 高 QPS（> 1000）且低延迟 → 线程模型撑不住。

### 本章小结

- 四种模式的性能差异在 1~2 ms 量级，**选型不该由性能决定**，该由"回复队列归谁管"决定。
- 四类失败里只有一类能被观测（超时），其余三类都伪装成超时或成功。幂等与对账不是可选项。
- 同步调用把 MQ 的"异步、可堆积"优势抹掉了，只留下"解耦"和"背压"。用它之前先问：这两点是不是真的需要。
- 超时值 = 容量下限。这是最容易忽略、也最容易出事故的参数。

---

## 第八章 结论

### 8.1 回到最初的问题

**RabbitMQ 能不能做同步调用？** 能，而且它的 Direct Reply-To 是三家里唯一"回复不落盘、不建队列"的原生机制（对比 `MQ选型对比.md` 第六章）。

**代价是什么？**

1. 没有错误语义，异常只能表现为超时；
2. 回复可能丢（volatile queue 至多一次）；
3. 调用方线程被占住，容量受超时支配；
4. 运维看不见回复队列（`list_queues` 里没有）。

**什么时候值得？** 只有当"必须经过 broker"是硬约束时。否则 gRPC 更好。

### 8.2 参数基线

| 参数 | 本例值 | 生产建议 | 理由 |
|---|---|---|---|
| `demo.rpc.reply-timeout` | 800 ms | 1~3 s，且 < 上游 HTTP 超时 | 超时 = 容量下限 |
| `spring.rabbitmq.listener.simple.concurrency` | 2~8 | 按 CPU 核数与 IO 比例 | 本例实测自动扩到 4 |
| `prefetch` | 20 | 10~50 | 太小浪费往返，太大失去公平 |
| `default-requeue-rejected` | **false** | **必须 false** | 否则毒消息无限重投 |
| 请求队列 | durable + DLX | 同 | 失败可追溯 |
| 回复方式 | Direct Reply-To | 同（除非要多进程共享回复） | 唯一不落盘的原生方案 |
| 消息 `delivery-mode` | 1（transient） | 1 | RPC 请求不需要持久化 |

### 8.3 十条落地纪律

1. **超时值写死并小于上游超时**，不要用默认 5 s。
2. **请求带业务唯一键**，服务端做幂等，`messageId` 不要用 UUID。
3. **异常返回错误对象，不要抛**——否则调用方只能等到超时。
4. **`default-requeue-rejected=false`** + 死信队列，两条都要。
5. **不要多实例共用固定回复队列**，要么拼实例名，要么用 Direct Reply-To。
6. **超时后不要盲目重试**，先查状态或走补偿。
7. **监控三件事**：超时率、`maxServiceMs` 与客户端 p99 的差、DLQ 深度。
8. **`maxServiceMs` 明显大于超时值**，说明有大量"处理完了但客户端已放弃"的请求——这是重复执行的信号。
9. **别用 `basic.get` 做同步调用**，它是同步拉取，绕过了 prefetch，性能极差。
10. **能异步就异步**。同步只是"看起来像调用"，不改变 MQ 的本质。

### 8.4 与另外三份文档的关系

- `RabbitMQ.md`：讲 broker 内部（存储、队列类型、流控、Khepri）。本文的第五章是它在 RPC 场景下的一个切面。
- `MQ选型对比.md`：讲三种 MQ 的取舍。本文的 7.5 是它 7.x 节"同步调用"的工程实证。
- 本文：把一个具体场景（Spring Boot 4.1.2 + RabbitMQ 4.4 的同步调用）从 API 打到协议帧，给出可复现的数字。

---

## 附录 A：源码证据索引

| 结论 | 证据 |
|---|---|
| 超时默认 5 s | `RabbitTemplate.java:170`（`DEFAULT_REPLY_TIMEOUT = 5000`） |
| 三路分派 | `RabbitTemplate.java:1878-1902` |
| 共享容器模式 | `RabbitTemplate.java:1989-2030` |
| 临时消费者模式 | `RabbitTemplate.java:1904-1978`，`basicConsume` 在 1955 |
| 固定队列模式 | `RabbitTemplate.java:1979-1987`，`setReplyAddress` 在 418 |
| 能力探测 | `RabbitTemplate.java:1066-1080`（`queueDeclarePassive` 在 1068） |
| 等待回复 | `RabbitTemplate.java:2131-2149` |
| 超时返回 null | `RabbitTemplate.java:2811-2820` |
| 回复分发 | `RabbitTemplate.java:2683-2713` |
| 容器初始 0 消费者、autoAck | `DirectReplyToMessageListenerContainer.java:48-53` |
| 借用/归还 channel | `DirectReplyToMessageListenerContainer.java:156-218` |
| correlationId 复制 | `AbstractAdaptableMessageListener.java:566-579` |
| 回复地址解析 | `AbstractAdaptableMessageListener.java:595-620` |
| 类型 hint 只认 ParameterizedTypeReference | `AbstractJacksonMessageConverter.java:258-263` |
| 三帧发送 | `AMQCommand.java:124-155` |
| `basicPublish` 构造命令 | `ChannelN.java:731-757` |
| 帧类型与结束符 | `AMQP.java:42-47`（`FRAME_METHOD=1`、`FRAME_END=206`） |
| 伪队列 consume 子句 | `rabbit_channel.erl:1426-1485` |
| autoAck 强制 | `rabbit_channel.erl:1476` |
| 单消费者限制 | `rabbit_channel.erl:1479` |
| 伪队列名生成 | `rabbit_channel.erl:1452` |
| 伪队列 declare 特判 | `rabbit_channel.erl:2585-2597` |
| reply_to 改写 | `rabbit_channel.erl:1208-1219`，调用点在 1324 |
| volatile 语义 | `rabbit_volatile_queue.erl:8-12` |
| 只允许创建者消费 | `rabbit_volatile_queue.erl:138` |
| 基名直接返回 existing | `rabbit_volatile_queue.erl:146-150` |
| 投递不落盘 | `rabbit_volatile_queue.erl:214-220`（`invoke_no_result`） |
| 信用语义 | `rabbit_volatile_queue.erl:266-286` |
| 经典 `convertSendAndReceive` 无类型信息，直接 `fromMessage(reply)` | `RabbitTemplate.java:1732-1742` |
| 经典 `sendAndReceive(routingKey, Message)` | `RabbitTemplate.java:1632-1639` |
| 临时回复队列：`useDirectReplyTo()` 返回 false | `RabbitTemplate.java:1056-1062` |
| 每次调用 `queueDeclare()` 服务端命名队列 | `RabbitTemplate.java:1920` |
| 请求 Message 不能自带 replyTo | `RabbitTemplate.java:1912-1914` |
| 无 hint 时按 `__TypeId__` 头取类型 | `AbstractJacksonMessageConverter.java:254-256`、`324-331` |
| `__TypeId__` 由发送方写入（类全名） | `AbstractJacksonMessageConverter.java:415-424`，`DefaultJacksonJavaTypeMapper.java:84-91` |
| 默认只信任 `java.util` / `java.lang` | `DefaultJacksonJavaTypeMapper.java:33-39` |
| 不在信任包即抛 `IllegalArgumentException` | `DefaultJacksonJavaTypeMapper.java:240-251` |
| 信任包按包名精确相等匹配 | `DefaultJacksonJavaTypeMapper.java:265-276` |
| Boot 把唯一的 `MessageConverter` 装进模板 | `RabbitAutoConfiguration.java:133-141`，`RabbitTemplateConfigurer.java:97-99` |
| `spring.rabbitmq.template.reply-timeout` 生效处 | `RabbitTemplateConfigurer.java:106` |

## 附录 B：复现步骤

前置：Docker Desktop 已启动、JDK 25、Maven 3.9+。

```bash
cd D:/code/workspace/rabbitmq-rpc-demo
cp .env.example .env          # 首次；里面有 RABBITMQ_USER / RABBITMQ_PASSWORD
docker compose up -d
docker compose ps             # 等 (healthy)，约 6 秒

mvn -q -DskipTests package
java -jar rpc-server/target/rpc-server-1.0.0.jar &
java -jar rpc-client/target/rpc-client-1.0.0.jar &

bash scripts/smoke.sh          # 四种模式 + 超时 + 异常 + 队列现状

java -jar rpc-client-classic/target/rpc-client-classic-1.0.0.jar &
BASE=http://127.0.0.1:8082 MODES="convert message fixed temp_queue" FAIL_MODE=convert bash scripts/smoke.sh
```

单独观察某一个模式：

```bash
curl -s -X POST 'http://127.0.0.1:8080/api/quote?mode=direct' \
  -H 'Content-Type: application/json' -d '{"sku":"SKU-1","quantity":3}'
curl -s http://127.0.0.1:8080/api/stats
```

## 附录 C：本机实测输出

### C.1 第一次调用（升级 Boot 4 的真实坑）

```
POST /api/quote?mode=direct  {"sku":"SKU-1","quantity":3}
→ http=400 {"timestamp":...,"status":400,"error":"Bad Request","path":"/api/quote"}

日志：
Resolved [HttpMessageNotReadableException: JSON parse error:
Cannot map `null` into type `long` (set `DeserializationFeature.FAIL_ON_NULL_FOR_PRIMITIVES`
to 'false' to allow)]
```

原因：`QuoteRequest.delayMs` 原本是 `long`，JSON 里没传 → null → Jackson 3 拒绝。改成 `Long` 后正常。

### C.2 服务端日志：reply_to 被改写的直接证据

```
收到请求 sku=SKU-1 qty=1 delayMs=0
  replyTo=amq.rabbitmq.reply-to.g1h2AA5yZXBseUAyNDkzMzEyMQAABTcAAAAAaxOObg==.TOPP3WZBRUeT1b1lw5YWIw==
  correlationId=a5bf0ff2-cb6d-4efc-a669-6a6dcc952c7e deliveryTag=1 redelivered=false

收到请求 sku=SKU-1 qty=1 delayMs=0
  replyTo=amq.rabbitmq.reply-to.g1h2AA5yZXBseUAyNDkzMzEyMQAABT8AAAAAaxOObg==.8UsD2C6NTo+XjFjRmFOwFg==
  correlationId=null deliveryTag=21 redelivered=false          ← temp 模式

收到请求 sku=SKU-1 qty=1 delayMs=0
  replyTo=rpc.quote.reply.client-a
  correlationId=a90d92c2-fc3f-4b9f-8c6f-415f31e7be67 deliveryTag=26 redelivered=false   ← fixed 模式
```

客户端代码里没有任何地方生成 `g1h2...` 这串东西，它只能来自 broker 的 `override_reply_to`。

### C.3 受控实验：200 次请求的协议指纹

四种模式各 50 次：

```
收到请求总数:              200
其中 reply_to 是命名队列:   50   (fixed)
其中 reply_to 是伪队列:    150   (direct + temp + raw)
不同伪队列名:              101   = 1 (direct) + 50 (temp) + 50 (raw)
correlationId=null:         50   (temp)
```

`direct` 50 次调用只产生 1 个伪队列名，`temp`/`raw` 各产生 50 个——与 5.2 的推断完全一致。

### C.4 队列与消费者：伪队列不可见

```
$ rabbitmqctl list_queues name messages consumers
name                      messages  consumers
rpc.quote.reply.client-a  0         1
rpc.quote.request.dlq     3         0
rpc.quote.request         0         3

$ rabbitmqctl list_consumers queue_name channel_pid ack_required
rpc.quote.reply.client-a  <rabbit@...1156.0>  true
rpc.quote.request         <rabbit@...1176.0>  true
rpc.quote.request         <rabbit@...1164.0>  true
rpc.quote.request         <rabbit@...1079.0>  true
```

**没有 `amq.rabbitmq.reply-to`**，也没有它的消费者。伪队列不落元数据，管理台查不到。

### C.5 两条失败路径

**超时但服务端成功**：

```
POST {"sku":"SKU-1","quantity":1,"delayMs":2000}
→ http=504 {"error":"timeout","message":"模式 direct 在 800ms 内没有收到回复","mode":"direct"}

GET /server/stats
→ {"handled":201,"failed":0,"avgServiceMs":9,"maxServiceMs":2000}
```

`handled` 从 200 涨到 201，`maxServiceMs=2000`——服务端处理完了，客户端已经放弃了。

**服务端异常**：

```
POST {"sku":"FAIL","quantity":1}
→ http=504 {"error":"timeout",...}

GET /server/stats
→ {"handled":201,"failed":1,...}

list_queues
→ rpc.quote.request.dlq  3  messages   （累计 3 条 FAIL）
```

### C.6 基准与并发

```
== 每种模式 200 次顺序调用（应用内计时，201 样本）==
temp    p50 7.111  p95 10.483  p99 18.194  max 26.549
direct  p50 5.556  p95  8.893  p99 16.276  max 45.403
raw     p50 6.058  p95  8.227  p99 13.276  max 15.109
fixed   p50 5.068  p95  6.751  p99  8.290  max  8.619

== 20 个并发（curl 进程并发）==
20 并发总耗时 722 ms
```

注：722 ms 包含 20 个 curl 进程的启动开销，只能定性说明"并发下排队明显"，不能当 QPS 指标。

### C.7 构建与单元测试

```
$ mvn -B test
Tests run: 7, Failures: 0, Errors: 0, Skipped: 0
BUILD SUCCESS
```

7 个测试覆盖：延迟分位数计算、成功响应映射、超时→504、传输失败→502、未知模式→400、`/api/info` 字段。

追加 `rpc-client-classic` 之后（同一命令）：

```
rpc-client           Tests run: 7,  Failures: 0, Errors: 0
rpc-client-classic   Tests run: 16, Failures: 0, Errors: 0
BUILD SUCCESS
```

16 个测试里值得留意的两个：`localDecodeDoesNotNeedTrustedPackage`（同一个不信任业务包的转换器，`message` 模式成功、`fromMessage(reply)` 抛 not in the trusted packages）与 `messageModeLeavesReplyToEmptyForTemplateToFill`（请求 Message 不带 replyTo）。

## 附录 D：经典写法——只用 sendAndReceive

第三章的入口是 `convertSendAndReceiveAsType(..., ParameterizedTypeReference<QuoteResponse>)`。但绝大多数教程写的是另外两个：

```java
Object reply = rabbitTemplate.convertSendAndReceive("rpc.quote.request", request);   // 传对象，收 Object
Message reply = rabbitTemplate.sendAndReceive("rpc.quote.request", message);          // 传 Message，收 Message
```

配套工程里的 `rpc-client-classic`（8082）只用这两个入口，对外同样是 `POST /api/quote?mode=...`，服务端不变。

### D.1 四种模式

| 模式 | 入口 | 回复地址 | 与第三章的对应关系 |
|---|---|---|---|
| `convert` | `convertSendAndReceive(routingKey, Object)` | `amq.rabbitmq.reply-to` | 与 `direct` 同一条通道，只是反序列化方式不同 |
| `message` | `sendAndReceive(routingKey, Message)` | `amq.rabbitmq.reply-to` | 同上 |
| `fixed` | `convertSendAndReceive(...)` | 命名队列 `rpc.quote.reply.client-classic` | 与 `fixed` 相同 |
| `temp_queue` | `convertSendAndReceive(...)` | 每次调用 `queueDeclare` 出的 `amq.gen-*` | 1.5 节表里"3.4 之前"那一代 |

装配上和 `rpc-client` 有一处不同：三个模板都交给 Boot 的 `RabbitTemplateConfigurer` 去配（`configurer.configure(template, connectionFactory)`），超时直接写在 `spring.rabbitmq.template.reply-timeout` 里，不再手写 `setReplyTimeout`。Boot 自己的模板也是这样配出来的（`RabbitAutoConfiguration.java:147-152`，`reply-timeout` 在 `RabbitTemplateConfigurer.java:106` 写入），容器里唯一的 `MessageConverter` 会被自动装进去（`RabbitAutoConfiguration.java:138`、`RabbitTemplateConfigurer.java:97-99`）。

### D.2 `convert`：回复的类型从哪里来

调用处没有写类型，所以 Spring 只能从消息本身找。链路很短：

1. `convertSendAndReceive` 发完拿到原始回复后，直接调 `getMessageConverter().fromMessage(replyMessage)`，没有任何类型提示（`RabbitTemplate.java:1732-1742`）。
2. 无参的 `fromMessage(Message)` 等于 `fromMessage(message, null)`（`AbstractJacksonMessageConverter.java:254-256`）。
3. `conversionHint` 不是 `ParameterizedTypeReference`，走 `getJavaTypeMapper().toJavaType(properties)`（`AbstractJacksonMessageConverter.java:328-330`）。
4. `toJavaType` 读消息头里的 `__TypeId__`，用类名加载类（`DefaultJacksonJavaTypeMapper.java:188-205`）。

这个 `__TypeId__` 头是被调方发回复时写进去的，值就是返回值的全类名（`AbstractJacksonMessageConverter.java:415-424` → `addHeader`，`DefaultJacksonJavaTypeMapper.java:84-91`）。**实测**（`message` 模式把回复头透传出来）：

```json
{"mode":"message","reply":{"sku":"SKU-1","quantity":3,...},"replyTypeId":"com.example.rabbitmq.rpc.contract.QuoteResponse"}
```

也就是说，**回复反序列化成什么类，是由对面决定的**。Spring 为此加了一道闸：类所在的包必须在信任列表里，而默认列表只有 `java.util` 和 `java.lang`（`DefaultJacksonJavaTypeMapper.java:33-39`）；不在列表里就抛 `IllegalArgumentException`（240-251 行）。**实测**，用不信任任何业务包的转换器再起一个实例：

```
POST /api/quote?mode=convert
→ http=502 {"error":"transport_error","message":"模式 convert 调用失败: The class
  'com.example.rabbitmq.rpc.contract.QuoteResponse' is not in the trusted packages: [java.util, java.lang]. ..."}

POST /api/quote?mode=fixed
→ http=502（同上）

POST /api/quote?mode=message
→ http=200
```

`rpc-client-classic` 的正常配置是 `new JacksonJsonMessageConverter("com.example.rabbitmq.rpc.contract")`。复现失败：

```bash
java -jar rpc-client-classic/target/rpc-client-classic-1.0.0.jar \
  --server.port=8083 --demo.rpc.trusted-package= --demo.rpc.fixed-reply-queue=rpc.quote.reply.untrusted
```

两个容易踩的细节：

- **信任包是精确匹配**：`isTrustedPackage` 用的是 `packageName.equals(trustedPackage)`（`DefaultJacksonJavaTypeMapper.java:265-276`）。信任 `com.example.rabbitmq.rpc` 不覆盖 `com.example.rabbitmq.rpc.contract`。
- **类名是契约的一部分**：契约类改名、移包，调用方会在运行期才失败（`failed to resolve class name. Class not found`），编译期发现不了。

`convertSendAndReceiveAsType` 没有这个问题：它带着本地的 `ParameterizedTypeReference`，走的是另一个分支（`AbstractJacksonMessageConverter.java:324-327`），根本不读 `__TypeId__`，也就不需要信任任何包。

### D.3 `message`：自己收发 Message

`sendAndReceive(routingKey, Message)` 直接进 `doSendAndReceive`（`RabbitTemplate.java:1632-1639`），后面与第三章完全相同。唯一的硬约束：**请求 Message 不能预先写 `replyTo`**，Spring 要自己填回复地址和 `correlationId`；临时队列路径上会直接断言失败（1912-1914 行），Direct Reply-To 路径上则静默覆盖（`saveAndSetProperties`，2098-2108 行）。

回复拿到手是原始 `Message`，类型在本地给出：

```java
QuoteResponse body = (QuoteResponse) ((SmartMessageConverter) converter).fromMessage(incoming, QUOTE_RESPONSE);
```

这里同样只能用 `ParameterizedTypeReference`（5.6 节的坑）。它与 `convert` 走同一条回复通道，**实测**延迟也在噪声范围内（D.5）。

### D.4 `temp_queue`：3.4 之前的老办法

`setUseTemporaryReplyQueues(true)` 让 `useDirectReplyTo()` 直接返回 false（`RabbitTemplate.java:1056-1062`），于是落到 `doSendAndReceiveWithTemporary`（1896 行），每次调用：

1. `channel.queueDeclare()` 声明一个服务端命名、独占、自动删除的队列（1920 行）；
2. 在它上面 `basicConsume`（1953 行）；
3. 发请求、等回复；
4. `basicCancel`（1962 行），队列随之自动删除。

**实测**三个现象：

- 被调方日志里 `replyTo=amq.gen-Peuu1G9PQiWpbqXuGmWI1w`，217 次调用对应 217 个互不相同的队列名；调用结束后 `list_queues` 里一个 `amq.gen-*` 都不剩。
- 同一批日志里 `correlationId=null`（217 条全是）。这条路径不设 `correlationId`，回复是靠"这个 channel 上只有这一个消费者"关联的，不是靠 ID。第三章的 `temp` 模式走的是同一段代码，所以 3.6 节与附录 C.3 看到的 `correlationId` 全为 null 是同一个原因。
- p50 14.21 ms，是 Direct Reply-To 的 2.6 倍。多出来的不是网络往返次数，而是 broker 每次都要真实创建、再删除一个队列。

### D.5 实测

每模式预热 5 次、顺序调用 200 次，应用内计时（**实测**）：

| 模式 | p50 | p95 | p99 |
|---|---|---|---|
| `message` | 5.48 ms | 7.71 ms | 15.38 ms |
| `fixed` | 5.53 ms | 7.28 ms | 13.02 ms |
| `convert` | 6.70 ms | 8.51 ms | 11.15 ms |
| `temp_queue` | 14.21 ms | 19.34 ms | 24.57 ms |

失败语义与第七章一致：`delayMs=2000` → 504，耗时 0.82 s；`sku=FAIL` → 504，耗时 0.84 s。另有一条只在 `convert` / `fixed` 出现的新失败：不信任契约包 → 502（D.2）。

第一次调用单独看：`convert` 首次 302.7 ms（共享回复容器此时才启动，并探测 broker 是否支持 Direct Reply-To），这也是 7.1 节"每模式预热 1 次后再计数"的原因。

### D.6 该用哪个

| 需求 | 用法 |
|---|---|
| 生产代码 | `convertSendAndReceiveAsType(..., ParameterizedTypeReference)`（第三章），或 `sendAndReceive` + 本地类型（D.3） |
| 快速验证、内部工具 | `convertSendAndReceive` 可以，但要显式信任契约包，并接受"类名即契约" |
| broker 低于 3.4 | 才有理由用临时回复队列；4.x 上没有任何场景该选它 |

## 附录 E：模式提炼——一次异步转同步

3.9 节用一句话带过了等待过程："按 `correlationId` 从 `replyHolder` 取出 `pendingReply`，`reply()` 一下，`CompletableFuture` 完成，阻塞线程被唤醒"。这条链路值得单独抽出来讲，因为它不是 Spring 的发明，而是一个通用的并发模式。

### E.1 定位：异步转同步

MQ 上没有"调用"，只有两条消息（1.1 节）。`sendAndReceive` 让它看起来像一次方法调用，靠的是：

> **底层全程异步，变的只是调用线程"愿意等"。**

这个模式通行的名字是 **sync-over-async**（同步地等待异步结果），在消息系统里也叫 **Request-Reply / Correlation**（请求-应答关联）。它只有三个部件：

| 部件 | 作用 | 在 `RabbitTemplate` 里 |
|---|---|---|
| **关联标识** | 随请求发出、随回复带回，把回复和请求对上 | `correlationId`，每次调用一个 UUID（2068） |
| **等待凭据** | 一个可以被另一条线程完成的句柄 | `PendingReply`，内部是 `CompletableFuture<Message>`（2784） |
| **交接点** | 调用线程往里写、回复线程往外取的并发表 | `replyHolder`，`ConcurrentHashMap`（189） |

### E.2 两条线程的完整时序

```
调用线程（Tomcat worker）                              回复线程（监听容器）
──────────────────────────────────                   ──────────────────────────────
① new PendingReply()                 2057
② replyHolder.put(id, pending)       2072   ← 先登记
③ 写 replyTo / correlationId          2099
④ basicPublish                       2140
⑤ pendingReply.get(timeout)  阻塞    2141 / 2813
      │                                                    ⑥ 收到回复，取 correlationId        2689
      │                                                    ⑦ replyHolder.get(id)               2702
      │                                                    ⑧ pendingReply.reply(msg)           2711
      │                                                      └ future.complete(msg)            2824
      └─ 被 ⑧ 唤醒，拿到 reply              2141
⑨ finally: replyHolder.remove(id)     2091
```

要点在于**先登记、后发送**（② 在 ④ 之前）。如果反过来，回复有可能赶在登记之前到达，⑦ 查不到等待者，这次调用就只能等到超时。

### E.3 关键代码

以下四段都在 `RabbitTemplate.java`（Spring AMQP 4.1.2），省略处用 `...` 标出。

**交接点**（189）：

```java
private final Map<Object, PendingReply> replyHolder = new ConcurrentHashMap<>();
```

**登记与清理**（`doSendAndReceiveAsListener`，2053）：

```java
final PendingReply pendingReply = new PendingReply();                 // 2057
String messageTag = null;
/* 2059-2066：调用方自带 id 时沿用，否则 ... */
if (messageTag == null) {
    messageTag = UUID.randomUUID().toString();                        // 2068
}
saveAndSetProperties(message, pendingReply, messageTag);              // 2070  写 replyTo / correlationId
this.pendingRepliesCounter.add(pendingReply);                         // 2071
this.replyHolder.put(messageTag, pendingReply);                       // 2072  ← 登记
if (noCorrelation) {
    this.replyHolder.put(channel, pendingReply);                      // 2074  临时队列模式：用 channel 做 key
}

Message reply;
try {
    reply = exchangeMessages(exchange, routingKey, message, correlationData, channel, pendingReply,
            messageTag);                                               // 2082  发出 + 等待
    ...
}
finally {
    this.replyHolder.remove(messageTag);                              // 2091  ← 清理
    if (noCorrelation) {
        this.replyHolder.remove(channel);                              // 2093
    }
}
return reply;
```

**发出与阻塞**（`exchangeMessages` 2131，`PendingReply` 2778）：

```java
doSend(channel, exchange, routingKey, message, mandatory, correlationData);            // 2140
reply = this.replyTimeout < 0 ? pendingReply.get()                                     // 2141
        : pendingReply.get(this.replyTimeout, TimeUnit.MILLISECONDS);
...
if (reply == null) {
    replyTimedOut(message.getMessageProperties().getCorrelationId());                  // 2144
}
return reply;

private static final class PendingReply {                                             // 2778
    private final CompletableFuture<Message> future = new CompletableFuture<>();       // 2784

    public @Nullable Message get(long timeout, TimeUnit unit) throws InterruptedException {
        try {
            return this.future.get(timeout, unit);                                     // 2813
        }
        catch (ExecutionException e) { throw RabbitExceptionTranslator.convertRabbitAccessException(e.getCause()); }
        catch (TimeoutException e) {
            return null;                                                               // 2819
        }
    }

    public void reply(Message reply) {
        this.future.complete(reply);                                                   // 2824
    }
```

**查表与完成**（`onMessage`，2683）：

```java
Object messageTag;
if (this.correlationKey == null) { // using standard correlationId property
    messageTag = message.getMessageProperties().getCorrelationId();                   // 2689
}
else { ... }
if (this.useChannelForCorrelation && channel != null && this.replyHolder.containsKey(channel)) {
    messageTag = channel;                                                             // 2696
}
if (messageTag == null) {
    throw new AmqpRejectAndDontRequeueException("No correlation header in reply");    // 2699
}

PendingReply pendingReply = this.replyHolder.get(messageTag);                         // 2702
if (pendingReply == null) {
    if (logger.isWarnEnabled()) {
        logger.warn("Reply received after timeout for " + messageTag);                // 2705
    }
    throw new AmqpRejectAndDontRequeueException("Reply received after timeout");      // 2707
}
else {
    restoreProperties(message, pendingReply);                                         // 2710
    pendingReply.reply(message);                                                      // 2711
    this.pendingRepliesCounter.release(pendingReply);                                 // 2712
}
```

### E.4 细节里的六个决定

骨架谁都能写，质量差别在边界情况上。Spring 在这六处做了取舍：

| # | 决定 | 代码 | 为什么要知道 |
|---|---|---|---|
| 1 | 先登记，后发送 | 2072 早于 2140 | 手写时顺序反了会出现偶发超时 |
| 2 | 超时返回 `null`，不抛异常 | 2818–2820 | 调用方必须判空；工程里把它转成 504（3.8） |
| 3 | 迟到的回复只告警，然后拒绝且不重投 | 2703–2707 | 没有线程会被唤醒，调用方只知道"超时"。这是 7.2 第 1 类失败在客户端的落点 |
| 4 | `replyTimeout < 0` 时无限期等待 | 2141 | 超时必须显式设置，默认 5000ms |
| 5 | 请求被 broker 退回时，让等待异常结束 | 2630–2633（`handleReturn`） | 前提是 `mandatory=true` 且没配 `returnsCallback`（2137–2139）；调用方拿到 `AmqpMessageReturnedException`，不用干等到超时。对应 7.2 第 4 类 |
| 6 | 临时队列模式用 channel 做关联 key | 2074、2695–2697 | 这个模式下请求不带 `correlationId`，靠"这个 channel 上唯一的等待者"对上。服务端日志里 `temp` 的 `correlationId=null`（附录 C.3）就是这个原因 |

另有一处容易被忽略：`pendingRepliesCounter`（2071 登记、2712 与 2161 释放）记录在途的等待数，`SimpleMessageListenerContainer` 停止时会先等这些回复，最多等 `shutdownTimeout`（`SimpleMessageListenerContainer.java:783`）。所以正常停服务时，正在等回复的线程不会被直接掐断。

### E.5 三十行的通用骨架

把上面的代码去掉 AMQP 的部分，剩下的就是模式本身。下面这个类在本机（JDK 25）编译并运行通过，源码在配套工程 `rpc-client` 的 `ReplyBridge.java`，单元测试 `ReplyBridgeTest` 覆盖正常唤醒、超时、迟到回复、并发不串号四种情况：

```java
public class ReplyBridge<T> {

    /** 交接点：correlationId → 等待中的 future。对应 RabbitTemplate.replyHolder */
    private final Map<String, CompletableFuture<T>> waiters = new ConcurrentHashMap<>();

    /** 调用线程执行：登记、发出请求、阻塞等待 */
    public T call(Consumer<String> sender, Duration timeout) throws Exception {
        String id = UUID.randomUUID().toString();
        CompletableFuture<T> future = new CompletableFuture<>();
        waiters.put(id, future);                                 // 1. 先登记
        try {
            sender.accept(id);                                   // 2. 再发出（id 随请求带走）
            return future.get(timeout.toMillis(), TimeUnit.MILLISECONDS);   // 3. 阻塞
        }
        finally {
            waiters.remove(id);                                  // 4. 成功、超时、异常都清理
        }
    }

    /** 回复线程执行：按 id 找到等待者并完成 */
    public boolean complete(String id, T reply) {
        CompletableFuture<T> future = waiters.get(id);           // 查表
        return future != null && future.complete(reply);         // 迟到的回复返回 false
    }
}
```

实际使用时，`sender` 里做 `basic.publish`（把 `id` 写进 `correlation_id`），消费者的 `handleDelivery` 里调 `complete(props.getCorrelationId(), body)`。

**实测**（JDK 25，`java BridgeDemo`）：

```
   回复线程: complete = true
1. 调用线程拿到 PONG，阻塞 156ms，waiters=0
2. 调用线程抛 TimeoutException，阻塞 102ms，waiters=0
   回复线程(迟到 200ms): complete = false
   迟到回复到达后 waiters=0
```

两段输出分别对应 E.4 的第 2、3 条：第 2 次调用超时 100ms、回复 300ms 后才到，`complete` 返回 `false`，没有线程被唤醒，`waiters` 里也不留残余。

骨架与 Spring 版本的差别：

| 骨架 | Spring 多做了什么 | 行 |
|---|---|---|
| key 只有 id | 临时队列模式额外用 channel 做 key | 2074、2695 |
| 超时抛 `TimeoutException` | 吞掉，返回 `null` | 2818–2820 |
| 迟到返回 `false` | 告警 + 拒绝且不重投 | 2703–2707 |
| 无 | 请求被退回时 `completeExceptionally` | 2630–2633 |
| 无 | 回复到达后恢复调用方原来的 `correlationId`（`restoreProperties`） | 2710、2716 |
| 无 | 在途计数，容器停止时等待 | 2071、2712 |

配套工程里的 `raw` 模式（`rpc-client` 的 `RawAmqpRpcClient.java` 70–111 行）是这个骨架的退化版：每次调用独占一个 channel、只有一个等待者，所以连表都不需要，一个 `BlockingQueue` 加上 `correlationId` 比对就够了。

`bridge` 模式（`ReplyBridgeRpcClient`）则是骨架的**完整实例**：一个 channel 常驻订阅 `amq.rabbitmq.reply-to`，回复由 AMQP 的 I/O 线程按 `correlationId` 调 `complete`，多个调用并发在途。实测 p50 4.82 ms、p95 6.60 ms（各 200 次，应用内计时），是五种模式里最快的——去掉 Spring 的类型头处理与 fast-reply 探测后，路径比 `direct` 还短一截。首次调用约 87 ms，是建连接加建订阅的冷启动成本。

### E.6 同一模式的其他实现

下面这些都没有在本文里逐行核对，只说明它们属于同一个模式：

| 场景 | 实现 | 关联标识 | 等待凭据 |
|---|---|---|---|
| Dubbo 同步调用 | `DefaultFuture` | 请求 id | 静态 `FUTURES` 表里的 future，`get(timeout)` 阻塞 |
| Netty | `ChannelFuture.sync()` | 无（一个操作一个 future） | `DefaultPromise.await()`，内部是 `wait()` / `notifyAll()` |
| JDK `HttpClient` | `sendAsync(...).get()` | 无 | `CompletableFuture` |

凡是"发出去的东西由另一条线程收回来"的场景，都可以套这个骨架：**标识 + 凭据 + 交接点，调用线程阻塞在凭据上**。

### E.7 代价与纪律

这个模式的代价只有一条，但它会放大成事故：**每个在途调用占一个线程**。

- 容量由超时值决定，而不是由平均耗时决定。7.4 的算式：200 个线程 × 6ms ≈ 33,000 QPS，换成 800ms 超时就只剩约 250 QPS。
- 下游一慢，线程就被占满，连带拖垮整个 Web 层。

由此得到六条纪律：

1. **超时必设，且远小于上游超时**。`replyTimeout < 0` 是无限等待（2141）。
2. **线程池要有上限，并配合熔断**。否则慢下游会耗尽所有线程。
3. **不要在事件循环线程里调用**（如 WebFlux 的 reactor 线程）。阻塞事件循环，整个服务都会停摆。
4. **超时不等于失败**。迟到的回复没有线程接收（2703–2707），服务端可能已经执行成功。重试之前先查状态或做幂等（7.2、7.3）。
5. **手写时先登记、后发送，清理放 `finally`**（E.4 第 1 条、2091）。清理漏掉就是内存泄漏。
6. **QPS 高或扇出多时，去掉阻塞**。用 `AsyncRabbitTemplate`：`convertSendAndReceiveAsType` 返回 `RabbitConverterFuture<C>`（`AsyncRabbitTemplate.java` 435–453，是 `CompletableFuture` 的子类，见 `RabbitFuture.java:26`），拿到 future 后用 `CompletableFuture` 编排，不占调用线程。如果本来就需要大量同步调用，换 gRPC（7.5）。

### E.8 小结

- `sendAndReceive` 是**异步转同步**：关联标识、等待凭据、交接点三个部件，调用线程阻塞在凭据上，回复线程按标识完成它。
- Spring 的实现要点是**先登记后发送**、**超时返回 `null`**、**迟到回复只告警**、**`finally` 清理**。
- 模式本身的代价是**一个在途调用占一个线程**，超时值因此决定了容量下限。
- 需要高并发时，换成 `AsyncRabbitTemplate` 保留 future，或者换 gRPC。

---

*文档版本：2026-12-05（同日追加附录 D、E）。所有"实测"数据来自 `/api/stats`、被调方日志与 `rabbitmqctl` 输出的当次运行。*
