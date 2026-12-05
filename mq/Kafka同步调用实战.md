# Kafka 同步调用实战：一次 sendAndReceive 的完整解剖

> 配套工程：`D:\code\workspace\kafka-rpc-demo`
> 技术栈：Spring Boot **4.1.1** / JDK **25** / Spring Kafka **4.1.1** / kafka-clients **4.2.1** / Kafka Broker **4.0**（KRaft，`apache/kafka:4.0.0`）/ Jackson **3.1.5**
> 关联文档：`RabbitMQ同步调用实战.md`（同题材的 RabbitMQ 版，附录 E 提炼了 sync-over-async 模式）、`MQ选型对比.md`（三种 MQ 的取舍）、`RabbitMQ.md`

---

## 如何读这份文档

这份文档只回答一个问题：**在 Kafka 上做同步调用，到底发生了什么？它比 RabbitMQ 差在哪？**

它不重复 Kafka 的一般机制（分区、副本、日志保留），而是沿着一条 RPC 记录的路径向下钻：从 Controller 的一行调用，到 `ReplyingKafkaTemplate` 的内部状态机，到 `ProducerRecord` 的头字节，到被调方如何把这两个头原样带回，再到回复记录被**两个消费组同时收到**时客户端如何对号入座。

全文与 RabbitMQ 版刻意保持**同构**：同一个报价服务、同一套 REST 语义、同一个错误模型（504 超时 / 502 传输失败）、同一份延迟口径（应用内计时、p50/p95/p99）。所以每一章都可以和 RabbitMQ 版并排读，差异本身就是结论。

阅读建议：

1. **想快速判断"能不能用"**：读 1.1~1.3 与 7.1~7.6，约十分钟。
2. **想照着写代码**：读第二章（工程）与第三章（三种模式的调用栈），代码可直接跑。
3. **想知道为什么 Kafka 没有 Direct Reply-To 的对应物**：读第五章，这是两种 MQ 本质差距的一章。
4. **要上生产**：读第七章，尤其是 7.3 的第五类失败（消费组再平衡）与 8.3 的落地纪律。
5. **想看踩坑**：直接翻附录 D，九个坑都有源码或日志证据。

### 证据约定

与 RabbitMQ 版相同，全文用 `文件:行号` 标注结论出处，分两类：

| 标记 | 含义 |
|---|---|
| **实测** | 在本机跑出来的结果，原始输出见附录 C |
| **源码** | 在具体版本源码里定位到的行，附录 A 汇总 |

四个源码基线：

| 组件 | 版本 | 位置 |
|---|---|---|
| Spring Kafka | 4.1.1 | 解压自 `spring-kafka-4.1.1-sources.jar`（`D:\tmp\kafka-src`） |
| kafka-clients | 4.2.1 | 工程运行时依赖（Boot 4.1.1 BOM 管理，从 fat jar 清单确认） |
| Spring Boot | 4.1.1 | 自动配置模块 `spring-boot-kafka` |
| Kafka Broker | 4.0.0（KRaft） | Docker 镜像 `apache/kafka:4.0.0`，来自 study-stack |

### 验证范围（重要）

本次端到端链路**已真实跑通**：Docker 起 Kafka 4.0 单节点（KRaft），两个 Spring Boot 进程，三种模式各 200 次调用（消费组稳定后），另有超时、服务端异常、强杀重启三条失败路径。所有延迟数字来自 `/api/stats`（应用内计时），不是估算。

但有三处没有验证，文中会标出：

- **多 broker 集群**：只跑了单节点，副本、ISR 收缩、机架感知未涉及。
- **万级并发**：并发只做了 20，未做压测级别的负载。
- **事务 / Exactly-Once**：请求与回复都是普通 `acks=all` 生产，未启用事务（RPC 场景通常也不需要，7.6 有说明）。

### 关于一个重要声明

**本文没有 RabbitMQ 版附录 E 的对应附录。** "异步转同步"这个模式（关联标识 + 等待凭据 + 交接点）在那份文档里已经提炼完毕，Kafka 版不是新模式，而是**同一模式在更不利的基础设施上的第二次实证**。第三章 3.9 用一张映射表完成对照，不再展开。

---

## 第一章 总览

### 1.1 一句话定位：Kafka 上没有"调用"，甚至没有"回复通道"

RabbitMQ 版 1.1 节说过：AMQP 0-9-1 里只有单向的 publish 和 deliver，"同步调用"是调用方在应用层自己拼出来的假象。

Kafka 版要再往下退一步：**连"回复通道"都没有协议级的对应物。**

```
调用方                                              被调方
  │                                                   │
  ├─ produce(请求记录,                                 │
  │     kafka_replyTopic=rpc.quote.reply,             │
  │     kafka_correlationId=X) ────────► 请求 Topic   │
  │                                    （追加到日志）  ├─ consume → 处理
  │  ← 线程阻塞在这个 future 上等 ─┐                   │
  │                               │                   ├─ produce(回复记录,
  │  ← consume(回复记录, correlationId=X) ◄────────────┘     kafka_correlationId=X)
  │  唤醒，按 X 找到等待者                              └─ kafka_replyTopic 头指的目的地
```

与 RabbitMQ 版的四组件表对比，右列全部换成了**应用层的头（header）**，broker 对它们一无所知：

| 组件 | 作用 | RabbitMQ（AMQP 属性） | Kafka（应用层头） |
|---|---|---|---|
| 请求地址 | 请求发给谁 | exchange + routing key | Topic + 分区（由 key 决定） |
| 回复地址 | 回复发到哪 | `reply_to` 属性（broker 会改写） | `kafka_replyTopic` 头（**broker 不改写、不解析**） |
| 关联 ID | 这条回复属于哪个请求 | `correlation_id` 属性 | `kafka_correlationId` 头 |
| 超时 | 等多久放弃 | 客户端本地计时，协议里没有 | 客户端本地计时，协议里同样没有 |

第二个关键差异藏在"回复地址"那一行。RabbitMQ 版第五章讲了 broker 如何把 `reply_to` 从字面量改写成连接私有的伪队列地址——**broker 亲自参与回复路由**。Kafka 的 broker 对 `kafka_replyTopic` 头做的唯一一件事是：把它当作 record batch 里的一串字节，原样 append 到日志，原样 fetch 给消费者。**回复去哪，完全由被调方的代码决定**——本工程被调方读出这个头，再手工构造一条 `ProducerRecord` 发出去（6.2）。

**协议本身依然不提供超时，也不提供"失败"语义**，这一点与 RabbitMQ 版完全一致，第七章的全部边界由此而来。

### 1.2 三种形态，同一套协议

工程里实现了三种形态，用同一个 broker、同一对 Topic、同一对头，差别只在"回复记录被谁消费、怎么匹配"：

| 模式 | 客户端实现 | 回复消费 | 每次调用的额外开销 |
|---|---|---|---|
| `replying` | Spring 官方 `ReplyingKafkaTemplate` | 模板内置的回复容器（独立消费组） | 0（模板登记 + 定时器调度超时） |
| `shared` | 手工复刻模板机制 | 常驻 `@KafkaListener`（另一个独立消费组） | 0（但每条回复两个组都收到） |
| `raw` | 原生 `KafkaProducer`/`KafkaConsumer` | `assign()` 直连分区，**不入消费组** | 每次调用 `endOffsets`（一次网络往返）+ `poll` 循环 |

**为什么没有 RabbitMQ 版 `temp` 模式的对应物**：每次调用现建一个 Topic 是**秒级的全集群元数据操作**。`CreateTopics` 要经 controller 写入 KRaft 元数据日志并广播到全部 broker，删除同理；而且 Topic 无法独占——任何消费组都可以订阅它，"独占回复通道"这个前提从数据模型上就不成立。RabbitMQ 版实测 `temp` 只比 `direct` 慢 28%（7.1），Kafka 上这条路**根本不可行**。

**服务端对三种模式完全无感知**：无论回复是模板要的、手工监听器要的还是裸客户端要的，协议只有一条——请求记录带 `kafka_replyTopic`（回复去哪）和 `kafka_correlationId`（谁要的）两个头，被调方原样带回（6.1）。这与 RabbitMQ 版"被调方零代码回复"（返回值即回复体）不同：Kafka 版被调方**必须自己读头、自己构造回复记录**，没有框架替它做（6.2）。

### 1.3 端到端时序（`replying` 模式）

```
Client 进程                          Broker                          Server 进程
─────────────                        ──────                          ────────────
① POST /api/quote
② serializer.toBytes()
   body=JSON, 类型头(__TypeId__)
③ sendAndReceive(record, 800ms)
   ├─ correlationStrategy: UUID→16字节 CorrelationKey
   ├─ 补写 kafka_replyTopic / kafka_correlationId 头
   ├─ new RequestReplyFuture + futures.put   ← 先登记
   ├─ send(record) ────────────────────────► ④ append 到 rpc.quote.request
   │    （acks=all：等全部 ISR 确认）             分区日志（key=sku 决定分区）
   │                                          ⑤ 消费组 quote-server 拉取
   │                                          ⑥ 反序列化（按类型头，信任契约包）
   │                                          ⑦ 业务处理
   │                                          ⑧ 手工构造回复 ProducerRecord：
   │                                             topic 从 kafka_replyTopic 头读出
   │                                             correlationId 头原样复制
   ├─ future.get(800ms) 阻塞                  ⑨ send(回复) ────────► append 到 rpc.quote.reply
   │                                                            ⑩ 回复容器的消费组拉取
⑪ 模板 onMessage:                              ⑩' shared 监听器组**同时**拉取
   futures.remove(correlationId)                                 （不属于自己的，丢弃）
⑫ future.complete(record)
⑬ future.get 返回 → value() 反序列化完成 → HTTP 200
```

> ⑨⑩ 是 Kafka 版与 RabbitMQ 版差异最直观的地方：RabbitMQ 的回复经由 broker 改写后的私有地址直达唯一消费者；Kafka 的回复是**一条落在共享 Topic 上的普通记录**，本工程里有两个消费组（`rpc-quote-reply-replying` 与 `rpc-quote-reply-shared`）**各收到一份**，各自按 correlationId 筛出属于自己的（**实测**：附录 C.2 的消费组清单）。广播的代价由客户端消化。

### 1.4 关键问题映射

| 问题 | 章节 | 结论 |
|---|---|---|
| 回复地址谁解析？ | 1.1 / 6.2 | broker 不解析；被调方读头后自己构造回复 |
| 回复会落盘吗？ | 4.5 | **会**。回复是普通记录，保留期默认 7 天——与 RabbitMQ volatile 队列正相反 |
| 为什么没有临时回复 Topic？ | 1.2 / 5.2 | 元数据全集群广播，秒级；且 Topic 无法独占 |
| 超时了会抛异常吗？ | 3.5 | **会**。`KafkaReplyTimeoutException` 异常完成 future，与 RabbitTemplate 返回 null 相反 |
| 服务端抛异常，客户端收到什么？ | 6.3 | 什么都收不到，等到超时（**实测**：504） |
| 重启调用方实例会怎样？ | 5.4 | 消费组要 15~45 秒才稳定，期间回复全超时（**实测**：41/200） |
| 多线程并发调用可以吗？ | 3.8 / 7.4 | replying/shared 可以；raw 不行（consumer 非线程安全，`synchronized` 串行） |
| 该不该用 Kafka 做 RPC？ | 7.5 / 7.6 | 比 RabbitMQ 更不该；理由见"什么时候才该用" |

### 1.5 版本演进：Kafka 的 Request-Reply 是纯客户端发明

与 RabbitMQ 的三代演进（每一代都有 broker 配合）相反，Kafka 这条线**从未获得过 broker 的任何支持**，演进全部发生在客户端库里：

| 阶段 | 实现方式 | 关键限制 |
|---|---|---|
| 2.0 之前 | 手写：共享回复 Topic + 自管 correlationId + `ConcurrentHashMap` | 没有官方抽象，每家各写一遍 |
| 2.1.3（`ReplyingKafkaTemplate` 引入） | 客户端封装：`futures` 表 + 内置回复容器 + 定时器超时 | broker 依旧不参与；回复容器占用一个消费组 |
| 2.6（`AggregatingReplyingKafkaTemplate`） | 聚合回复（一问多答） | 同上 |
| 4.1.x（本文） | `RequestReplyFuture` 已经**就是** `CompletableFuture<ConsumerRecord<K,R>>` | 旧 API `getReplyPayload()` 已移除（**源码**：`RequestReplyFuture.java:31`，直接 `get(...).value()`） |

这解释了一个选型判断：Kafka 版的"官方支持"只到**客户端便捷层**为止。`ReplyingKafkaTemplate` 的 620 行源码里没有任何 broker 侧配合——对比 RabbitMQ 版第五章 broker 里专门的 `rabbit_volatile_queue` 队列类型，两种 MQ 的官方投入方向完全不同。

### 1.6 章节地图

```
第二章 工程结构        —— 四个模块、契约里的头名、装配
第三章 调用方调用栈    —— replying 的六步、shared 的手工复刻、raw 的裸客户端   ★ 三种形态
第四章 协议层          —— ProducerRecord、头是字节数组、回复会落盘
第五章 Broker 侧       —— 为什么 Kafka 帮不上忙：临时 Topic、消费组、fetch 等待   ★ 差距所在
第六章 被调方          —— 读头、手工回帖、异常变成静默
第七章 语义与边界      —— 实测对比、第五类失败（再平衡）、何时该用
第八章 结论            —— 参数基线、落地纪律
附录 A 证据索引        —— 结论 → 文件:行号
附录 B 复现步骤
附录 C 本机实测输出
附录 D 踩坑实录        —— 九个坑，每个都有源码或日志证据
```

---

## 第二章 工程结构

### 2.1 模块划分

```
kafka-rpc-demo/
├── pom.xml                 Boot 4.1.1 parent，Java 25
├── kafka-contract/         两个 record + Topic 名与头名常量，零依赖
├── kafka-server/           被调方，8091
├── kafka-client/           调用方，8090
├── scripts/smoke.sh        一键跑完三种模式 + 两条失败路径
└── postman/                接口集合
```

依赖方向与 RabbitMQ 版相同：`client → contract`、`server → contract`，两边互不依赖。契约独立是同步调用能成立的前提，这一点不随 MQ 改变。

### 2.2 契约：头名也是契约的一部分

`kafka-contract` 里除了两个 record，还有一类 RabbitMQ 版没有的东西——**协议头名常量**：

```java
public final class RpcTopics {
    public static final String REQUEST_TOPIC = "rpc.quote.request";
    public static final String REPLY_TOPIC = "rpc.quote.reply";
    public static final String HDR_CORRELATION_ID = "kafka_correlationId";
    public static final String HDR_REPLY_TOPIC = "kafka_replyTopic";
}
```

RabbitMQ 版的协议属性（`reply_to`、`correlation_id`）定义在 AMQP 规范里，写代码的人天然知道；Kafka 版的这两个头是**纯粹的双方约定**——`kafka_correlationId` 这个名字来自 Spring Kafka 的惯例（`KafkaHeaders.CORRELATION_ID`），但你完全可以换成自己的名字，只要收发两边一致。**协议的每一层都下沉到了应用层**，这是"Kafka 不是为 RPC 而生"的第一个证据。

`QuoteResponse` 带一个 `sequence` 序号（被调方单调递增），排障时比时间戳更直接：两次 200 响应的 sequence 能对出"有没有重复执行"。

### 2.3 被调方装配

```java
@Bean NewTopic requestTopic() {
    return TopicBuilder.name(RpcTopics.REQUEST_TOPIC).partitions(3).replicas(1).build();
}
@Bean NewTopic replyTopic() {
    return TopicBuilder.name(RpcTopics.REPLY_TOPIC).partitions(3).replicas(1).build();
}
```

两个 `NewTopic` bean 依赖 Boot 自动装配的 `KafkaAdmin` 在启动时向 broker 申报，无需手工建 Topic。分区数 3 与监听并发一致。

`application.yml` 里三个值得注意的配置：

```yaml
consumer:
  value-deserializer: org.springframework.kafka.support.serializer.ErrorHandlingDeserializer
  properties:
    spring.deserializer.value.delegate.class: org.springframework.kafka.support.serializer.JacksonJsonDeserializer
    spring.json.trusted.packages: com.example.kafka.rpc.contract
    spring.json.value.default.type: com.example.kafka.rpc.contract.QuoteRequest
    spring.json.use.type.headers: true
```

1. **`ErrorHandlingDeserializer` 包住真正的反序列化器**。反序列化失败不会让消费循环卡死，而是把异常写进头里交给错误处理器。
2. **`trusted.packages` 显式信任契约包**。`JacksonJsonSerializer` 默认 `addTypeInfo=true`，会在记录头里写类型全名，消费端默认只信任 `java.*`——这与 RabbitMQ 版附录 D.2 的 `__TypeId__` 信任包机制同源，连默认行为都一样（附录 D.2）。
3. **`ack-mode: record`** 是配合 `sku=FAIL` 的测试路径用的（6.3）。

与 RabbitMQ 版最大的不同：**被调方的"回复"不依赖任何框架魔法**。`QuoteRequestListener` 注入的是普通 `KafkaTemplate`，回复是手工构造的 `ProducerRecord`（6.2）。

### 2.4 调用方装配

调用方是三种模式差异的全部所在（`ClientKafkaConfig`）：

```java
// ① 生产者工厂：acks=all + linger=0
conf.put(ProducerConfig.ACKS_CONFIG, "all");
conf.put(ProducerConfig.LINGER_MS_CONFIG, 0);
return new DefaultKafkaProducerFactory<>(conf, new StringSerializer(), new JacksonJsonSerializer<>());

// ② 回复消费者工厂：类型在本地写死
conf.put(ConsumerConfig.AUTO_OFFSET_RESET_CONFIG, "latest");
return new DefaultKafkaConsumerFactory<>(conf, new StringDeserializer(),
        new JacksonJsonDeserializer<>(QuoteResponse.class, false));   // useHeadersIfPresent=false

// ③ 模板：构造器收【容器】不是工厂
ReplyingKafkaTemplate<String, QuoteRequest, QuoteResponse> template =
        new ReplyingKafkaTemplate<>(rpcProducerFactory, replyingReplyContainer);
template.setBinaryCorrelation(false);     // correlationId 用可读 UUID 字符串
template.setSharedReplyTopic(true);       // "无主回复是常态"，日志降为 debug
template.setDefaultReplyTimeout(properties.getReplyTimeout());
```

四个设计点：

1. **`acks=all` + `linger=0`**。同步调用要的是"发出去了就尽快到达"：`linger=0` 取消微批等待，`acks=all` 保证请求不会因为 leader 切换而丢。代价是延迟略高，但 RPC 的正确性优先于吞吐。
2. **`useHeadersIfPresent=false`：回复类型在本地写死**。这是刻意选择：回复消费端**不信服务端写的类型头**，只按本地 `QuoteResponse.class` 反序列化。RabbitMQ 版 5.6 的坑（类型提示只认 `ParameterizedTypeReference`）与 D.2 的信任包问题在这里被一并绕开——与 RabbitMQ 版"message 模式 + 本地类型"是同一个思路。
3. **模板构造器收的是 `ConcurrentMessageListenerContainer` 实例**，不是 `ConsumerFactory`——这是 Spring Kafka 4.x 的行为（与一些旧教程不同），回复容器因此可以单独调 `setConcurrency(1)`、指定 `groupId`。
4. **`setSharedReplyTopic(true)`**。回复 Topic 与 shared/raw 模式共用，模板会收到大量"没有登记等待者"的回复。不设置的话模板把每一次都当 `error` 级日志打（`ReplyingKafkaTemplate.java:606-615`：`sharedReplyTopic=true` 走 `debug`，否则 `error`）——这是共享回复 Topic 的第一个可见代价。

**两个回复消费组**是装配里最反直觉的部分：`replying` 模板的内置容器（组 `rpc-quote-reply-replying`）与 shared 模式的 `@KafkaListener`（组 `rpc-quote-reply-shared`）**属于不同消费组**，每一条回复两个组各收到一份，各自按头筛出自己的。Kafka 的消费组语义是"组内竞争、组间广播"——**"每条回复只投递给一个调用方"这件事在 Kafka 上不存在**（5.3 展开）。

### 2.5 运行

```bash
# Kafka 用 study-stack 的（apache/kafka:4.0.0，宿主机 127.0.0.1:9092）
cd /d/code/workspace/docker-stacks/study-stack && docker compose up -d kafka

cd /d/code/workspace/kafka-rpc-demo && mvn -o package -DskipTests
java -jar kafka-server/target/kafka-server-1.0.0.jar   # 8091
java -jar kafka-client/target/kafka-client-1.0.0.jar   # 8090

bash scripts/smoke.sh
```

**实测**：Topic 由 `KafkaAdmin` 在应用启动时申报，无需手工建；调用方启动后**第一次调用前要等回复容器完成分区分配**（3.7 与 5.4 的重要伏笔：这个分配在重启后可能要等 15~45 秒）。

### 本章小结

- 契约里多了 RabbitMQ 版没有的成员：**头名常量**。Kafka 的 RPC 协议从属性层一路下沉到应用层，没有协议背书。
- 被调方的装配重点是**反序列化的信任链**（ErrorHandlingDeserializer + trusted packages）；它必须**手工回帖**，没有"返回值即回复"的魔法。
- 调用方的复杂度在三种模式各自的回复消费方式上：模板内置容器、独立监听器、裸客户端直连分区。**两个回复消费组同时收到每条回复**是共享 Topic 的固有代价。
- 回复类型**本地写死**（`useHeadersIfPresent=false`），一并绕开类型头信任与 Jackson 3 类型提示两个坑。

---

## 第三章 调用方：一次 sendAndReceive 的完整调用栈

### 3.1 入口只有一行

```java
RequestReplyFuture<String, QuoteRequest, QuoteResponse> future =
        this.replyingTemplate.sendAndReceive(record, timeout);
return future.get(timeout.toMillis(), TimeUnit.MILLISECONDS).value();
```

`record` 是手工构造的 `ProducerRecord`（key=`sku`、value=`QuoteRequest`、头里预写了 `kafka_replyTopic`）。这一行往下有六步，全部在 `ReplyingKafkaTemplate.java`（Spring Kafka 4.1.1）。

### 3.2 sendAndReceive 的六步

```java
public RequestReplyFuture<K, V, R> sendAndReceive(ProducerRecord<K, V> record,
        @Nullable Duration replyTimeout) {                          // 417
    Assert.state(this.running, "Template has not been started");
    ...
    CorrelationKey correlationId = this.correlationStrategy.apply(record);   // 423  ① 生成关联 ID
    Headers headers = record.headers();
    boolean hasReplyTopic = headers.lastHeader(this.replyTopicHeaderName) != null;
    if (!hasReplyTopic && this.replyTopic != null) {
        headers.add(new RecordHeader(this.replyTopicHeaderName, this.replyTopic));  // ② 补回复地址头
    }
    Object correlation = this.binaryCorrelation ? correlationId : correlationId.toString();
    byte[] correlationValue = this.binaryCorrelation
            ? correlationId.getCorrelationId()
            : ((String) correlation).getBytes(StandardCharsets.UTF_8);
    headers.add(new RecordHeader(this.correlationHeaderName, correlationValue));    // ③ 写关联头
    RequestReplyFuture<K, V, R> future = new RequestReplyFuture<>();
    this.futures.put(correlation, future);                          // 441  ④ 先登记
    try {
        future.setSendFuture(send(record));                         // 443  ⑤ 发送，send future 挂上去
    }
    catch (Exception e) {
        this.futures.remove(correlation);                           // 445
        throw new KafkaException("Send failed", e);
    }
    scheduleTimeout(record, correlation, timeout);                  // 449  ⑥ 排定超时
    return future;
}
```

逐步对照 RabbitMQ 版 3.9（`doSendAndReceiveAsListener`）：

| 步骤 | ReplyingKafkaTemplate | RabbitTemplate | 一致性 |
|---|---|---|---|
| ① 生成关联 ID | `defaultCorrelationIdStrategy`：UUID 压成 16 字节（497-507） | `UUID.randomUUID()` 字符串 | 同源，编码不同 |
| ②③ 写回复地址 + 关联头 | 直接写 record 头（426-440） | 写 AMQP 属性（2070） | 同构 |
| ④ 先登记后发送 | `futures.put`（441）早于 `send`（443） | `replyHolder.put`（2072）早于 `doSend`（2140） | **完全一致**——先登记后发送是模式的铁律 |
| ⑤ 发送 | `send(record)`，send future 挂在回复 future 上 | `doSend`（2140） | Kafka 多一层：发送本身也是异步的 |
| ⑥ 超时 | `scheduleTimeout`（449） | `pendingReply.get(timeout)`（2141） | **语义相反**，见 3.5 |

两个小差异值得展开：

- **`binaryCorrelation` 的默认值是 `true`**（`ReplyingKafkaTemplate.java:113`）：correlationId 默认是 UUID 压缩成的 16 字节二进制（`defaultCorrelationIdStrategy`，497-507），放进头里是一串不可读的字节。本工程 `setBinaryCorrelation(false)` 换成可读 UUID 字符串（94 行），**实测**被调方日志里每个请求的 correlationId 都是明文（附录 C.3）——排障时的体验差别巨大，性能影响可忽略（16 字节 vs 36 字节）。
- **模板不主动补 `kafka_replyTopic` 头的场景**：本工程调用前自己把 `kafka_replyTopic` 头写进 record（`QuoteRpcService` 77 行），模板在 426 行检测到已有就跳过。构造模板时也可以传构造器参数指定固定回复 Topic（模板字段 `replyTopic`，源码 94 行附近），两种写法效果相同。

### 3.3 RequestReplyFuture 的双层结构

```java
public class RequestReplyFuture<K, V, R> extends CompletableFuture<ConsumerRecord<K, R>> {   // 31

    private volatile @Nullable CompletableFuture<SendResult<K, V>> sendFuture;               // 33
}
```

**它是两个 future 的复合体**：

- **自身**：`CompletableFuture<ConsumerRecord<K, R>>`，由回复容器线程在 `handleReply` 里 `complete`（551）或异常完成——语义是"**对方处理完了**"。
- **`sendFuture`**：`send(record)` 的返回值，由 producer 的 I/O 线程在 broker `acks=all` 确认后完成——语义是"**broker 收下了**"。

这两层对应 RabbitMQ 版不存在的一条时间线：Kafka 的发送确认（broker append 完成）与对方处理完成之间隔着**整条消费链路**。工程里 `SharedReplyRpcClient` 注释里那句话就是为它写的："发送确认（acks=all 的 broker 回执）不等于对方处理完；真正的等待在 await"（47 行）。7.3 的四类失败表会看到，"发送成功但处理失败"在两边都是伪装成超时的。

**注意 4.1.1 的 API 变化**：`RequestReplyFuture` 已经**就是** `CompletableFuture<ConsumerRecord<K, R>>`（31 行），旧教程里的 `future.getReplyPayload()` 已移除，直接 `future.get(...).value()` 拿 `ConsumerRecord` 再取 `.value()`。

### 3.4 等待与双超时竞态

工程里的等待代码（`QuoteRpcService.replyingCall`，74-101）：

```java
try {
    RequestReplyFuture<String, QuoteRequest, QuoteResponse> future =
            this.replyingTemplate.sendAndReceive(record, timeout);
    return future.get(timeout.toMillis(), TimeUnit.MILLISECONDS).value();
}
catch (ExecutionException ex) {
    if (ex.getCause() instanceof KafkaReplyTimeoutException) {    // 模板调度器的超时
        throw new RpcTimeoutException(...);
    }
    throw new RpcFailedException("等待回复失败", ex.getCause());
}
catch (TimeoutException ex) {                                     // JDK get 自己的超时
    throw new RpcTimeoutException(...);
}
```

**两个超时都要接住，这不是防御性编程，是真实竞态**：模板的 `scheduleTimeout` 用 `ThreadPoolTaskScheduler` 在 `timeout` 之后异常完成 future（3.5），而调用线程的 `future.get(timeout)` 也在同一个时刻到期。谁先触发取决于调度器精度与线程调度，**实测**两条路径都出现过（附录 C.4：日志里两种超时消息都有）。如果只接 `ExecutionException`，JDK 超时先到时程序会直接把 `TimeoutException` 逃逸成 500。

### 3.5 超时：异常完成，不是返回 null

```java
private void scheduleTimeout(ProducerRecord<K, V> record, Object correlationId, Duration replyTimeout) {  // 453
    this.scheduler.schedule(() -> {
        RequestReplyFuture<K, V, R> removed = this.futures.remove(correlationId);                // 455
        if (removed != null && !removed.isDone()) {
            ...
            if (!handleTimeout(correlationId, removed)) {
                removed.completeExceptionally(new KafkaReplyTimeoutException("Reply timed out")); // 460
            }
        }
    }, Instant.now().plus(replyTimeout));
}
```

**这是与 RabbitTemplate 最重要的语义差异**：

| | RabbitTemplate | ReplyingKafkaTemplate |
|---|---|---|
| 超时后 | `pendingReply.get(timeout)` 返回 `null`（`RabbitTemplate.java:2818-2820`） | future **异常完成**，`KafkaReplyTimeoutException`（460） |
| 调用方 | 必须判空，null 无法区分失败类型 | `catch ExecutionException` 拿到明确的超时异常 |
| `futures` 表 | `replyHolder` 靠 `finally` 清理（2091） | 定时器 `futures.remove`（455）——**登记项由超时调度器负责摘除**，调用方 `get` 异常完成后无需再清理 |

`handleTimeout`（474）是留给子类的扩展点（返回 `true` 表示"我处理了，别异常完成"）；`isPending`（486）提供"这条 correlationId 还在等吗"的查询。默认超时 5 秒（`DEFAULT_REPLY_TIMEOUT = Duration.ofSeconds(5)`，88 行），本工程显式配 800ms。

一个隐藏的心智负担：**超时是定时器驱动的，不是 get 的守卫**。即使调用方 `future.get()` 抛出 JDK 超时提前返回，定时器仍会在时刻到点时 `futures.remove` 把登记项摘掉——**迟到的回复因此总是"无主"的**，与 RabbitMQ 版"迟到回复只告警"的行为殊途同归（3.6）。

### 3.6 回复到达：对号入座与无主回复

回复容器拉到记录后，走 `onMessage`（509）→ `handleReply`（522）：

```java
private void handleReply(ConsumerRecord<K, R> record) {
    Header correlationHeader = record.headers().lastHeader(this.correlationHeaderName);
    Object correlationId = null;
    if (correlationHeader != null) {
        correlationId = this.binaryCorrelation
                ? new CorrelationKey(correlationHeader.value())
                : new String(correlationHeader.value(), StandardCharsets.UTF_8);
    }
    if (correlationId == null) {
        this.logger.error(() -> "No correlationId found in reply: ...");     // 531
    }
    else {
        RequestReplyFuture<K, V, R> future = this.futures.remove(correlationId);   // 536
        if (future == null) {
            logLateArrival(record, correlationId);                            // 539
        }
        else {
            Exception exception = checkForErrors(record);                     // 543
            if (exception != null) {
                future.completeExceptionally(exception);                      // 546
            } else {
                future.complete(record);                                      // 551
            }
        }
    }
}
```

与 RabbitMQ 版 `onMessage`（2683）逐行对应：取关联头 → 查表 → 摘除 → 完成 future。三处细节：

1. **`futures.remove` 是取即删**（536）——future 完成的同时登记项消失，天然防重复投递（同一条回复被同组消费两次时，第二次查不到）。
2. **无主回复的日志级别由 `sharedReplyTopic` 决定**（606-615）：`true` 走 `debug`（"共享 Topic 下无主回复是常态"），`false` 走 `error`。本工程开了 `true`，但 shared 模式的手工监听器把"迟到/无主"打成了 `info`（`SharedReplyListener` 49 行）——因为对它来说这不是常态而是**可观测的信号**。
3. **`checkForErrors`（565）** 检查反序列化异常头与用户 `replyErrorChecker`。回复的反序列化失败会**异常完成等待方**——调用方拿到 502 而不是超时，这是 Kafka 版比 RabbitMQ 版干净的一处（RabbitMQ 版回复反序列化失败只能在消费端日志里看到）。

### 3.7 shared 模式：把模板手工复刻一遍

`SharedReplyRpcClient`（36-56）就是 3.2 的六步的裸写版：

```java
public QuoteResponse call(QuoteRequest request, java.time.Duration timeout) {
    String correlationId = UUID.randomUUID().toString();
    this.registry.register(correlationId);                    // 纪律一：先登记、后发送
    try {
        ...
        record.headers().add(RpcTopics.HDR_REPLY_TOPIC, ...);
        record.headers().add(RpcTopics.HDR_CORRELATION_ID, ...);
        this.template.send(record).get(timeout.toMillis(), TimeUnit.MILLISECONDS);   // 发送确认也要等
    }
    catch (Exception ex) {
        this.registry.remove(correlationId);
        throw new RpcFailedException("请求发送失败", ex);
    }
    return this.registry.await(correlationId, timeout);       // 真正的等待
}
```

三个部件与 RabbitMQ 版附录 E.1 的表逐一对应：

| 部件 | RabbitTemplate | ReplyingKafkaTemplate | SharedReplyRegistry |
|---|---|---|---|
| 关联标识 | `correlationId` 属性 | 16 字节 `CorrelationKey` / 可读 UUID | 可读 UUID 字符串 |
| 等待凭据 | `PendingReply`（内含 `CompletableFuture`） | `RequestReplyFuture` 本身 | `CompletableFuture<QuoteResponse>` |
| 交接点 | `replyHolder`（`ConcurrentHashMap`） | `futures`（`ConcurrentHashMap`） | `waiters`（`ConcurrentHashMap`） |

`SharedReplyRegistry.await`（36-58）的三条纪律直接写在注释里：**先登记后发送**、**成功超时失败都清理**（`finally` 里 `remove`，54-57）、**迟到回复返回 false**（`complete` 61-64）。与 RabbitMQ 版附录 E.5 的三十行骨架（`ReplyBridge`）行为一致——同一模式，第三次实证。

与模板的唯一行为差异：shared 模式**额外等了发送确认**（48 行 `send(record).get(...)`）。模板的 `sendAndReceive` 只把 sendFuture 挂上，不等待它——发送失败时通过 `sendFuture` 的异常传播给等待方。两种写法都正确，手工版更显式。

### 3.8 raw 模式：绕开 Spring Kafka，也绕开消费组

`RawKafkaRpcClient` 用原生 `KafkaProducer`/`KafkaConsumer` 手写整条链路（80-119），证明"机制本身"：

```java
public synchronized QuoteResponse call(QuoteRequest request, Duration timeout) {   // synchronized！
    ensureReplyPartitions();                                   // partitionsFor + assign，只做一次
    var endOffsets = this.consumer.endOffsets(this.replyPartitions);                  // ① 显式定位到末尾
    this.replyPartitions.forEach(p -> this.consumer.seek(p, endOffsets.get(p)));

    String correlationId = UUID.randomUUID().toString();
    ...手工 JSON、手工两个头...
    this.producer.send(record).get(timeout.toMillis(), TimeUnit.MILLISECONDS);        // ② 发送

    long deadline = System.nanoTime() + timeout.toNanos();
    while (System.nanoTime() < deadline) {                                            // ③ poll 循环
        ConsumerRecords<String, byte[]> records = this.consumer.poll(Duration.ofMillis(50));
        for (ConsumerRecord<String, byte[]> candidate : records) {
            if (correlationId 不匹配) continue;      // 别人的回复，跳过
            return this.mapper.readValue(candidate.value(), QuoteResponse.class);
        }
    }
    throw new RpcTimeoutException(...);
}
```

三个关键决定，每个都有实测背书：

1. **`assign()` 不入消费组**（127）。消费组的分区分配要经历 join → sync → 心跳 → 分配，强杀重启后要等 `session.timeout.ms` 才稳定（5.4 的 41/200 事故）。`assign()` 直连分区，**完全绕开再平衡**——这是 raw 模式对失败场景免疫的根本原因，也是它唯一真正的优势。
2. **先定位到末尾，再发送**（85-86）。回复会落在共享 Topic 上，消费位置必须保证"回复一定在我前面"。**`seekToEnd` 是懒生效的**（要等下一次 poll 才确定位置），所以用 `endOffsets()` + `seek()` 显式拿末尾 offset——一次网络调用、同步生效、无歧义（附录 D.5 的坑）。
3. **`fetch.max.wait.ms=50` + `min.bytes=1`**（75-76）。Kafka 消费者的空 fetch 会挂在 broker 上等数据或等满 `fetch.max.wait.ms`（默认 500ms）。默认配置下 raw 的 p50 **实测**稳定在 444ms 量级；调到 50ms 后降到 23ms 量级（附录 D.6）。RPC 等回复要的是"一到就醒"，这个参数就是"醒"的粒度。

`synchronized` 是被迫的：`KafkaProducer` 与 `KafkaConsumer` 都不是线程安全的。整条调用串行化，20 并发下 raw 耗时 1.68s，对比 replying 1.16s（**实测**，附录 C.6）——吞吐换正确性，这也解释了 raw p50（17.58ms）比 replying（10.84ms）高的主要成分：每次调用的 `endOffsets` 一次往返 + 串行排队。

### 3.9 同一模式的映射表

三种实现 + RabbitMQ 版两份实现，都是 RabbitMQ 版文档附录 E 提炼的那个模式：

| 部件 | RabbitTemplate | ReplyBridge（骨架） | ReplyingKafkaTemplate | SharedReplyRegistry |
|---|---|---|---|---|
| 关联标识 | correlationId 属性 | UUID | CorrelationKey / UUID 字符串 | UUID 字符串 |
| 等待凭据 | `PendingReply.future` | `CompletableFuture<T>` | `RequestReplyFuture` 本身 | `CompletableFuture<QuoteResponse>` |
| 交接点 | `replyHolder` | `waiters` | `futures` | `waiters` |
| 超时语义 | 返回 `null` | 抛 `TimeoutException` | 异常完成 | 抛 `RpcTimeoutException` |
| 迟到回复 | 告警 + 拒绝 | 返回 `false` | `logLateArrival`（debug/error） | 返回 `false` + `info` 日志 |
| 登记清理 | `finally`（2091） | `finally` | 超时定时器（455） | `finally` + 发送失败分支 |

**模式没有变，变的是基础设施能给什么。** RabbitMQ 给了"独占的回复通道"（伪队列），所以 RabbitTemplate 还要处理"channel 做 key"这种额外情况；Kafka 只给"共享的日志"，所以两种实现都要在应用层承担"每条回复可能被多个消费者看见"的过滤成本。

### 3.10 本章小结

- `sendAndReceive` 内部六步与 RabbitTemplate 同构，**先登记后发送**的铁律不变。
- `RequestReplyFuture` 是双层结构：send future（broker 确认）与回复 future（对方处理完）语义不同，别混淆。
- **超时是异常完成**（`KafkaReplyTimeoutException`），不是返回 null——比 RabbitMQ 版干净，但 `future.get` 的 JDK 超时与调度器超时存在竞态，两个都要接。
- shared 模式证明模板没有魔法；raw 模式证明协议没有魔法。三者协议完全一致：**两个头**。
- raw 的三个实测教训：`assign` 免疫再平衡、`endOffsets+seek` 代替懒 `seekToEnd`、`fetch.max.wait.ms` 决定空等粒度。

---

## 第四章 协议层：一条请求在 Kafka 里是什么

### 4.1 ProducerRecord：五个字段决定一切

```java
new ProducerRecord<>(RpcTopics.REQUEST_TOPIC,   // topic
                     request.sku(),             // key → 决定分区
                     request);                  // value
record.headers().add("kafka_replyTopic", ...);  // 头
```

| 字段 | 本例取值 | RPC 语义 |
|---|---|---|
| topic | `rpc.quote.request` | 请求地址（对应 AMQP exchange + routing key） |
| key | `sku` | **分区路由**：同 sku 落同一分区（4.2 的副作用） |
| value | JSON 字节 | 负载 |
| headers | 两个 RPC 头 | 回复地址 + 关联 ID（协议层没有的，都在这） |
| timestamp | 由 producer 补 | broker 端按它做保留期计算 |

**key 分区的顺序性副作用**：同 sku 的并发 RPC 请求会落到同一分区，被同一消费者线程串行处理。本例 `concurrency=3`、3 分区，`SKU-1` 的两个并发请求天然串行——这可以当特性用（同一实体的操作有序），也可以当事故源（一个热点 sku 堵住一个分区）。**实测**数据全部来自 `SKU-1` 单 key，所以测得的是"单分区串行"的上界；多 key 混合时吞吐会更高，但延迟分布会更宽。

### 4.2 头是字节数组：没有类型系统，没有默认约定

AMQP 0-9-1 的 `reply_to`/`correlation_id` 是规范定义的强类型属性字段，wire format 固定；Kafka 的 header 是 `(String key, byte[] value)` 对，**broker 不解释、不校验、不转换**。

由此带来三条与 RabbitMQ 版完全不同的性质：

1. **编码是双方约定**。Spring Kafka 写 `kafka_correlationId` 头时用 UTF-8 字符串（`binaryCorrelation=false`）或原始 16 字节（默认），被调方与回复消费方必须用**完全一致**的解码方式。`ReplyingKafkaTemplate.handleReply` 里那个 `binaryCorrelation` 分支判断（526-528）就是在读这条约定——**发和收两边的 `setBinaryCorrelation` 不一致时，没有任何一层会报错，你只会收到全量超时**。
2. **头随 record batch 一起落盘**。头是记录的一部分，append 进日志、复制进副本、fetch 给消费者，全程原样。broker 对 `kafka_replyTopic` 的全部"处理"就是复制字节。
3. **头的数量影响消息大小但不影响路由**。想塞 traceId、用户身份、重试次数，都是加头——对比 AMQP 的 14 个固定属性位。

### 4.3 类型头与信任链

`JacksonJsonSerializer` 默认 `addTypeInfo=true`，会往头里写类型全名（Spring Kafka 的类型头机制，与 Spring AMQP 的 `__TypeId__` 同源同构）。消费端有两档选择：

| 档位 | 配置 | 信任要求 | 对应 RabbitMQ 版 |
|---|---|---|---|
| 按头反序列化 | `useHeadersIfPresent=true`（默认） | 必须信任对面写的类名 | 附录 D.2 的 `convert` 模式 |
| 本地写死 | `JacksonJsonDeserializer<>(QuoteResponse.class, false)` | 无需信任任何包 | 附录 D.2 的 `convertSendAndReceiveAsType` / D.3 `message` 模式 |

本工程两条路各用一处：**服务端**按请求的类型头反序列化（`spring.json.use.type.headers: true` + `trusted.packages: com.example.kafka.rpc.contract`），**客户端回复**本地写死。不对称的原因：请求类型变化少、服务端可以静态信任一个契约包；回复消费端是模板/监听器共用的工厂，本地写死最稳。

### 4.4 请求-响应协议与 RPC 的错觉

一个容易混淆的点：**Kafka 的客户端-broker 协议本身就是 request-response 的**（每次 produce/fetch 都是"请求 → 响应"配对，像 HTTP）。但那是**客户端与 broker 之间**的传输协议；调用方与被调方之间没有任何直接连接，"调用"是靠**两条独立 produce、两条独立 consume 拼出来**的。对比 AMQP：RabbitMQ 的客户端-broker 协议同样是 request-response（publish 后 broker 可以回 ack），同样不构成调用。**两种 MQ 在这一点上没有任何区别**——RPC 永远是应用层拼装，broker 只做搬运。

### 4.5 回复会落盘：与 RabbitMQ 正相反的性质

RabbitMQ 版第五章的结论是"回复不落盘"（volatile 队列：不存元数据、不缓冲、至多一次）。Kafka 版正相反：

| 性质 | RabbitMQ（Direct Reply-To） | Kafka（共享回复 Topic） |
|---|---|---|
| 回复是否持久化 | **否**，投递即焚，丢了就丢 | **是**，append 进日志，保留期默认 7 天 |
| 回复是否可能"迟到后补投" | 不可能（队列不缓冲） | **可能**——消费位移回拨、新实例 `auto.offset.reset=latest` 之外的组，都可能再收到旧回复 |
| 回复的可见性 | 不可见（`list_queues` 查不到） | **完全可见**——任何有读权限的组都能消费全部回复 |
| "回复丢失"的语义 | 普遍（至多一次） | 罕见（除非保留期过） |

这一条把"可靠"两个字重新定价了。**回复不丢**听起来是优点，但 RPC 要的不是"回复 eventually 在日志里"，是"回复尽快到达唯一等待者"。Kafka 的持久化对 RPC 是纯负担：占磁盘、可被旁观、迟到的回复会被不知情的消费者当新鲜数据消费（本工程 raw 模式用"先定位末尾再发送"硬扛这一点，5.4）。而它换来的只有一条：**审计能力**——所有请求与回复都留在日志里，这是 RabbitMQ 的 RPC 给不了的。7.6 的"什么时候才该用"会回到这条。

### 4.6 本章小结

- ProducerRecord 五字段里，**key 决定分区**，同 key 串行是特性也是事故源。
- 头是字节数组：编码约定、二进制相关性开关，发收两端不一致就全量超时且无报错。
- 类型头信任链与 Spring AMQP 同构；本工程"服务端信头、客户端不信"的不对称配置是有意为之。
- **回复会落盘、可旁观、可迟到**——与 RabbitMQ volatile 队列正相反，RPC 语境下是负担大于收益。

---

## 第五章 Broker 侧：为什么 Kafka 帮不上忙

这是全文差距最集中的一章。RabbitMQ 版第五章的标题是"reply_to 是怎么被改写的"——broker 亲自下场；这一章的标题是反问：**Kafka 的 broker 为什么做不到同样的事**。

### 5.1 回复通道的三个候选，只剩一个

要在 Kafka 上给调用方一个"回复去哪"的地址，只有三种候选：

| 候选 | 做法 | 结论 |
|---|---|---|
| A. 每调用一个 Topic | 每次请求前 `CreateTopics`，回复后删除 | **不可行**，见 5.2 |
| B. 每实例一个独占 Topic | 实例启动时建 `rpc.quote.reply.<instanceId>`，用自己的消费组独占 | 可行但重：Topic 数量随实例数线性增长，且仍要消费组（5.4 的再平衡问题一分不少） |
| C. 共享 Topic + correlationId | 所有实例共用一个回复 Topic，按头筛 | **现实选择**，`ReplyingKafkaTemplate` 的设计（模板字段 `replyTopic` 支持固定地址，但默认推荐共享 + 头） |

本工程三种模式全部落在 C 上。**共享是被迫的**：Kafka 没有"只属于一个连接的临时通道"。

### 5.2 为什么临时 Topic 不可行

RabbitMQ 版的 `temp` 模式（每次调用 `queueDeclare` 一个 `amq.gen-*`）在 Kafka 上的对应操作是 `CreateTopics` + `DeleteTopics`，两者都是**全集群元数据事件**：

创建请求落到 controller，写入 KRaft 元数据日志；元数据变更广播到全部 broker；客户端还要等元数据刷新才能看到新 Topic。这个链路是**秒级**的，与 RabbitMQ 单节点上毫秒级的临时队列声明差一个数量级以上；再加上删除、以及"每秒上千次调用就产生上千次元数据事件"的放大效应，这条路在架构上就被堵死了。**结论与 README 一致：Kafka 上没有 temp 模式，也不可能有。**

### 5.3 消费组模型：广播与竞争的错配

Kafka 消费组的核心规则：**组内竞争**（一条记录只投给组内一个成员）、**组间广播**（每个组都收到全量）。

RPC 需要的是：**一条回复只给一个等待者**——正好是"组内竞争"。所以理想形态是"所有调用方实例加入同一个回复消费组"。但这样又撞上两个问题：

1. **组内成员的分区分配是均衡制**，不是按需路由。回复按 `key=sku`（回复记录的 key 是请求 key，6.2）落分区，实例 A 的等待者可能全部挤在分区 0 的分配里，分区 1/2 的回复却分配给了实例 B——**A 的回复被 B 消费，而 B 筛完头只能丢弃**。没有机制保证"回复去到等它的实例"。
2. **再平衡打断等待**（5.4）。

于是所有现实实现（包括 Spring 官方模板）都退回"**每组一个实例的广播模式**"：每个调用方实例自己的回复消费组，收全量、筛头、丢弃别人的。本工程的两个消费组（replying + shared）就是最小演示——**一个进程、两个组、每条回复两份**。

对比 RabbitMQ：`amq.rabbitmq.reply-to` 伪队列**连接私有**，broker 保证回复只投给创建它的 channel，没有广播、没有筛选、没有浪费。这一条的差距不是性能（筛选是微秒级的），是**模型**：Kafka 的消费组模型为"一群消费者分摊一条流"设计，与"一对一的应答"正交。

### 5.4 两个实测坑：fetch 等待与再平衡

**坑一：空 fetch 的 500ms。** KafkaConsumer 的 fetch 请求挂在 broker 上，直到有数据或 `fetch.max.wait.ms`（默认 500ms）到期。raw 模式下调用线程在回复未到时发起 fetch，**实测** p50 稳定在 444ms 量级；把 `fetch.max.wait.ms` 调到 50、`fetch.min.bytes=1` 后降到 23ms 量级（附录 D.6）。

> 机制说明：broker 对空 fetch 的挂起等待由 purgatory 管理，`min.bytes=1` 意味着"有任何数据就放行"，但回复落盘与 fetch 到达的时序使大量 fetch 空等——更深层的行为（fetch session 与数据到达的交互）本文没有继续深挖，工程上的结论是明确的：**RPC 回复消费者的 `fetch.max.wait.ms` 必须调小**。`ReplyingKafkaTemplate` 的常驻容器受同样参数影响，但它的消费是常驻的、fetch 是连续的，症状不明显。

**坑二：强杀实例后的再平衡窗口。** 进程被 kill 时消费者来不及发 LeaveGroup 请求，broker 要等 `session.timeout.ms`（4.0 默认 45s）才把它踢出组，之后才触发再平衡。窗口内：

- 新实例的回复容器**没有分区分配**，`waitForAssignment` 挂着；
- replying/shared 的**所有调用超时**——回复其实已经产生并落盘，但没有人消费它们；
- **实测**：强杀 client 后立刻重启，200 次调用 41 次超时，日志可见"请求入组 → 约 15 秒后才完成分配"（附录 C.5）。
- **raw 完全免疫**：`assign()` 不加入任何组，分区分配是本地的，重启后立刻可用。

三条缓解路径（生产建议）：优雅停机（给消费者发 LeaveGroup 的机会）；调小 `session.timeout.ms`（代价是误判踢出的概率上升）；static membership（`group.instance.id`，重启不触发再平衡，但要求实例数不变）。

### 5.5 延迟的物理下限

把一次成功的 replying 调用拆开，Kafka 链路至少包含四次网络往返：

```
① produce 请求        client → broker（等 acks=all 确认）      ~1 往返
② 消费拉取            server consumer fetch ← broker           ~1 往返（fetch.max.wait 影响这里）
③ produce 回复        server → broker（等 acks=all）           ~1 往返
④ 回复拉取            reply container fetch ← broker           ~1 往返
```

**实测**：replying p50 10.84ms，其中服务端业务处理平均 5.61ms（`/server/stats`，附录 C.7）——**传输开销约 5ms**。对比 RabbitMQ 版 direct 模式：p50 5.56ms，其中服务端处理 ~5ms——**传输开销约 0.6ms**。约一个数量级的差距来自：Kafka 每一跳都是"追加 + 拉取"，RabbitMQ 的 Direct Reply-To 是"路由即投递"，中间没有 append、没有 fetch 轮询、没有 acks 等待。

### 5.6 本章小结

- Kafka broker 对 RPC 的支持度是**零**：不解析头、不临时建通道、不定向投递。
- 临时 Topic 不可行（元数据全集群广播）；每实例独占 Topic 可行但重；共享 Topic + 头筛选是唯一现实解。
- 消费组的"组内竞争、组间广播"与"一对一应答"正交，广播模式的筛选成本由客户端永久承担。
- 两个实测坑：`fetch.max.wait.ms` 决定空等粒度（444ms → 23ms）；强杀后的再平衡窗口让回复消费中断 15~45s（41/200 超时），`assign` 模式免疫。
- 传输开销比 RabbitMQ 的 Direct Reply-To 高约一个数量级（5ms vs 0.6ms）。

---

## 第六章 被调方：读头、回帖、静默

### 6.1 调用链

```
KafkaMessageListenerContainer 消费线程（quote-server 组，3 并发）
  └─ @KafkaListener QuoteRequestListener.onMessage(ConsumerRecord<String, QuoteRequest>)
       ├─ 读 kafka_replyTopic / kafka_correlationId 头（48-49）
       ├─ replyTopic == null → warn + 丢弃（52-56）        ← 无头请求无法回复
       ├─ delayMs > 0 → Thread.sleep（65-73）              ← 模拟慢处理
       ├─ sku == FAIL → throw（74-76）                     ← 模拟业务失败
       └─ 手工构造回复 ProducerRecord：
            topic  = 从 kafka_replyTopic 头读出（86）
            key    = 请求 key 原样（86）
            头     = kafka_correlationId 原样复制（87-89）
            value  = QuoteResponse（JacksonJsonSerializer 写类型头）
       └─ template.send(replyRecord)（99）
```

与 RabbitMQ 版 6.1 的调用链对比，本质区别一目了然：RabbitMQ 版的 `handleResult` 由框架把**返回值**变成回复消息（`postProcessResponse` 自动复制 correlationId、`getReplyToAddress` 自动解析 reply_to）；Kafka 版的每一步都是**手写的**——读头、判空、构造、复制头、send。框架唯一代劳的是序列化器在 value 上写类型头。

**为什么不用 `@SendTo`？** Spring Kafka 支持 `@SendTo` 注解让监听方法"返回值即回复"（框架自动复制 `kafka_replyTopic`/`kafka_correlationId` 头）。本工程刻意手写，原因有三：教学上把协议裸露出来（与 raw 模式呼应）；工程上需要控制回复的 key 与头细节（比如复制 `kafka_replyPartition` 头，90-93 行）；以及 6.3 的异常路径需要完全自主。

### 6.2 头的复制是手动的、逐个的

```java
ProducerRecord<String, QuoteResponse> replyRecord =
        new ProducerRecord<>(new String(replyTopic, StandardCharsets.UTF_8), record.key(), reply);
if (correlationId != null) {
    replyRecord.headers().add(KafkaHeaders.CORRELATION_ID, correlationId);      // 88
}
byte[] replyPartition = header(record, KafkaHeaders.REPLY_PARTITION);
if (replyPartition != null) {
    replyRecord.headers().add(KafkaHeaders.REPLY_PARTITION, replyPartition);    // 93
}
```

RabbitMQ 版 6.3 的 `postProcessResponse`（框架自动"请求的 correlationId 是什么，回复就是什么"）在这里是**一行 if**。少复制一个头，对应模式的等待者就永远醒不了——而且**没有框架会替你检查**。这就是"协议在应用层"的代价在服务端的落点：RabbitMQ 版被调方"什么都不用做"就能回复；Kafka 版被调方写错一个头名，故障形态是**全量超时**。

### 6.3 异常路径：重试、跳过、永远没有回复

被调方抛异常（`sku=FAIL`）时：

1. `DefaultErrorHandler` 接管，**默认重试 9 次、间隔 0ms**（`SeekUtils.DEFAULT_BACK_OFF = new FixedBackOff(0, 9)`，`SeekUtils.java:63`；`DEFAULT_MAX_FAILURES = 10`，57 行）；
2. 重试耗尽后**跳过**这条记录，位移照常提交；
3. **没有任何回复产生**；
4. 调用方等到超时。

**实测**（附录 C.8）：`POST {"sku":"FAIL"}` → 504；服务端日志可见同一条 offset 被**连续消费 10 次**（1 原始 + 9 重试，每次都抛同一个异常），之后继续消费后续记录。

与 RabbitMQ 版 6.5 对比，三个不同点：

| | RabbitMQ（本工程配置） | Kafka（默认行为） |
|---|---|---|
| 业务异常的归宿 | 死信队列（`default-requeue-rejected=false` + DLX） | 重试 10 次后**跳过**，消息直接消失（位移已提交） |
| 失败消息的可追溯性 | 在 DLQ 里，可以人工检查 | **无**——只能靠日志 |
| 客户端感知 | 超时（一样） | 超时（一样） |

**"跳过"比"进死信"更危险**：RabbitMQ 版失败请求躺在 DLQ 里，运维能看见；Kafka 版失败请求被位移提交抹掉，唯一痕迹是应用日志。生产上至少要配一个 `DeadLetterPublishingRecoverer` 把耗尽的消息写到死信 Topic——这是 Kafka 版没有做而 RabbitMQ 版默认做到的。

与前两章同理，**客户端看到的与"服务端根本没收到"完全一样**——HTTP 有 5xx，MQ-RPC 只有超时，这条结论不随 MQ 改变。生产上更优的做法也与 RabbitMQ 版相同：**把错误当成正常响应返回**（catch 后返回带 `errorCode` 的 QuoteResponse），让调用方区分"业务失败"与"链路失败"，不用等满超时。

### 6.4 本章小结

- 被调方的回复是**手工拼装**的：读头、判空、构造记录、逐个复制头。协议在应用层意味着服务端也要为协议负责。
- 异常路径是"重试 10 次（0ms 间隔）→ 跳过 → 静默"：客户端超时，消息无痕迹。**默认行为比 RabbitMQ 的 DLX 更差**，必须补死信 Topic。
- 错误语义的生产解法与 RabbitMQ 版一致：返回错误对象，不要抛。

---

## 第七章 语义与边界

### 7.1 实测：三种模式到底差多少

环境：Windows 11 + Docker Desktop（WSL2），Kafka 4.0 单节点（KRaft），broker / server / client 同机，JVM 25 默认 GC，消息体约 200 字节，消费组稳定后每模式预热 5 次、顺序调用 200 次，应用内计时：

| 模式 | p50 | p95 | p99 | 结果 |
|---|---|---|---|---|
| `shared` | **10.29 ms** | 11.92 ms | 13.20 ms | 200/200 |
| `replying` | 10.84 ms | 12.59 ms | 13.81 ms | 200/200 |
| `raw` | 17.58 ms | 20.11 ms | 21.26 ms | 200/200 |

解读：

- **`shared` 与 `replying` 基本持平**（差 0.55ms，在噪声内）。模板的封装（定时器、Observation 包裹）没有引入可测量的额外延迟——瓶颈在 broker 的四次往返，不在框架。这印证了 RabbitMQ 版同样的结论：框架开销不是变量，基础设施才是。
- **`raw` 慢 68%**，成分明确：每次调用一次 `endOffsets` 往返 + `synchronized` 串行（consumer 非线程安全）。**实测** 20 并发：replying 1.16s vs raw 1.68s（附录 C.6）。raw 的价值在失败免疫与协议透明，不在性能。
- 三种模式的 p99/p50 都在 1.3 倍以内——单节点、无持久化压力下，Kafka 的延迟**抖动很小**（对比 RabbitMQ 版 direct 的 p99/p50 ≈ 2.9 倍，来自 channel 池争用）。低抖动是 append-only 日志 + 定长拉取的天然性质，这是 Kafka 少数占优的一项。

### 7.2 与 RabbitMQ 同口径对比

同机、同消息体、同 800ms 超时、同应用内计时口径：

| 模式 | p50 | p95 | p99 |
|---|---|---|---|
| RabbitMQ `fixed` | 5.07 ms | 6.75 ms | 8.29 ms |
| RabbitMQ `direct` | 5.56 ms | 8.89 ms | 16.28 ms |
| RabbitMQ `bridge`（手写骨架） | 4.82 ms | 6.60 ms | — |
| Kafka `shared` | 10.29 ms | 11.92 ms | 13.20 ms |
| Kafka `replying` | 10.84 ms | 12.59 ms | 13.81 ms |
| Kafka `raw` | 17.58 ms | 20.11 ms | 21.26 ms |

差距（约 +5ms）可以精确分解（5.5）：acks=all 的发送确认 + 回复的 append + 两次消费拉取。**这不是优化能抹平的**——Direct Reply-To 把回复投递做成"路由即投递"，Kafka 把它做成"追加 + 轮询拉取"，架构上就差这一截。

再叠一层语义对比：

| 维度 | RabbitMQ | Kafka |
|---|---|---|
| 回复通道独占性 | broker 保证（连接私有伪队列） | 无，客户端筛头 |
| 回复通道临时性 | 有（即用即弃） | 无（建 Topic 是秒级元数据操作） |
| 回复落盘 | 不落盘（volatile） | 落盘（保留 7 天） |
| 传输开销（同机） | ~0.6 ms | ~5 ms |
| 延迟抖动（p99/p50） | 1.5~2.9 倍 | **~1.3 倍** |
| 组再平衡 | 无此概念 | 重启窗口 15~45s（实测） |

**性能、独占性、临时性三项全输，只有抖动和审计赢。**

### 7.3 五类失败，Kafka 比 RabbitMQ 多一类

RabbitMQ 版 7.2 的四类失败在 Kafka 上全部存在（协议不提供失败语义这一点一模一样），且新增一类：

| # | 情况 | 调用方看到 | 实际发生了什么 | 后果 |
|---|---|---|---|---|
| 1 | 服务端慢，客户端先超时 | 504 | **服务端最终处理成功**，回复落盘但没人等了 | 重复执行 |
| 2 | 回复消费者不可达（再平衡窗口） | 504 | 服务端成功，回复**已落盘**，等窗口过了才会被消费 | 重复执行；且**迟到的回复可能被新实例当新数据消费**（4.5） |
| 3 | 请求重复投递（producer 重试） | 200（两次） | 服务端执行两次 | 重复副作用 |
| 4 | 请求根本没进日志 | 504 | 什么都没发生 | 业务丢失 |
| 5 | **消费组再平衡打断回复消费** | 504（成片） | 回复堆积在日志里，15~45 秒后一次性涌入 | 成片超时；恢复瞬间 reply 容器消费积压 |

第 1 类与 RabbitMQ 版同机理。第 5 类是 Kafka 特有（5.4，**实测** 41/200），它的行为模式也最隐蔽：**故障是成片的、有时间窗的、自我恢复的**——监控上表现为"超时率突然 100% 然后 45 秒后归零"，很容易被误判为网络抖动而放过。

所以 RPC over Kafka 的幂等要求与 RabbitMQ 版相同且更重：**幂等键 + 对账 + 对成片超时的告警规则**（不是"超时率 > X"而是"超时率 > X 持续 > session.timeout"）。

### 7.4 线程模型：与 RabbitMQ 完全一致

`future.get(timeout)` 阻塞的是 Tomcat 工作线程，容量公式不变：

```
理论 QPS ≈ 线程数 ÷ 平均阻塞时间
```

- 平均 11ms、200 线程 → 约 18,000 QPS（乐观）；
- **超时 800ms、200 线程 → 约 250 QPS**（悲观，所有请求都超时）。

RabbitMQ 版 7.4 的全部结论原样适用：**超时值决定容量下限**；超时必须远小于上游 HTTP 超时；线程池要配上限与熔断；高 QPS 场景换异步（`sendAndReceive` 返回的本来就是 `CompletableFuture`，这是 Kafka 版**比 RabbitMQ 版方便的一点**——异步是原生形态，`AsyncRabbitTemplate` 那个额外的类在这里不需要）。

raw 模式额外多一层：`synchronized` 把并发调用串行化，容量 = 1 ÷ (平均耗时)，20 并发实测 1.68s vs replying 1.16s（附录 C.6）。

### 7.5 和 gRPC / HTTP 比，差在哪

在 RabbitMQ 版 7.5 的表上加一行 Kafka：

| 维度 | MQ 同步调用（Kafka） | MQ 同步调用（RabbitMQ） | gRPC |
|---|---|---|---|
| 典型 p50（同机） | 10~18 ms（**实测**） | 5~7 ms（**实测**） | 0.5~2 ms |
| 错误语义 | 没有，只有超时 | 没有，只有超时 | status code + trailers |
| 负载均衡 | 分区路由（key 哈希） | 消费者竞争 | xDS/Resolver 成熟 |
| 顺序保证 | **同 key 有序**（分区） | 无 | 无（需应用层） |
| 请求留痕可重放 | **是**（日志保留期） | 部分（死信） | 否 |
| 再平衡风险 | 有（15~45s 窗口） | 无 | 无 |
| 耦合 | 低（只依赖 Topic 名） | 低 | 中（proto + 服务发现） |

结论与 RabbitMQ 版相同且更强：**除了"必须经过 broker"和"需要请求留痕/同 key 顺序"这两个 Kafka 特有理由，gRPC 在每个维度都更合适——而 Kafka 的劣势比 RabbitMQ 又多一层。**

### 7.6 什么时候才该用

**该用的场景（比 RabbitMQ 版更少，但有两个 Kafka 特有的）**：

1. **架构里只有 Kafka 通道**。生产网到核心网只放行 9092；或被调方是只消费 Kafka 的遗留/第三方系统。
2. **需要请求留痕与可重放**。审计要求"每一笔询价都留档"——Kafka 的持久化日志免费给这个能力，RabbitMQ 的 RPC 给不了（回复即焚）。
3. **同 key 顺序是硬需求**。同一账户/同一订单的操作必须串行——分区路由免费给这个能力，gRPC/HTTP 都要应用层做。
4. **想复用已有的 Kafka 集群与运维体系**，不想为一个低频 RPC 引入第二个 MQ。

**不该用的**：低延迟查询、高 QPS、需要明确错误码、内部服务间的常规调用——全部理由与 RabbitMQ 版 7.6 相同，且因为 5ms 的传输开销和再平衡风险，阈值应更保守。

### 本章小结

- 三种模式 p50 差距由"谁消费回复"决定，但**基础设施决定了全部的量级**（10~18ms vs RabbitMQ 的 5~7ms）。
- Kafka 低抖动、可审计、同 key 有序三项占优；独占性、临时性、低延迟、错误语义全输。
- 失败从四类变五类：**再平衡窗口**是 Kafka 特有的、成片的、自我恢复的故障形态，监控规则要按窗口写。
- 线程模型与 RabbitMQ 完全一致；异步形态（`CompletableFuture`）反而比 RabbitMQ 版更原生。

---

## 第八章 结论

### 8.1 回到最初的问题

**Kafka 能不能做同步调用？** 能。`ReplyingKafkaTemplate` 的六步（3.2）干净利落，双 future 结构清晰，超时语义（异常完成）甚至比 RabbitTemplate 的"返回 null"更好。shared 模式证明它没有魔法，raw 模式证明协议只需要两个头。

**代价是什么？**

1. 回复通道无法独占——每条回复按消费组广播，筛选成本永久由客户端承担；
2. 临时回复通道不存在——建 Topic 是全集群元数据操作，秒级；
3. 传输开销高一个数量级——追加 + 拉取 vs 路由即投递（同机 +5ms）；
4. 消费组再平衡——强杀后的 15~45 秒窗口让回复消费成片中断；
5. 回复会落盘——可被任何有权限的组旁观，迟到的回复可能被当新鲜数据。

**什么时候值得？** 只有当"必须经过 Kafka"是硬约束时，或 7.6 的两个 Kafka 特有理由（留痕重放、同 key 顺序）成立时。

**与 RabbitMQ 的最终判断**（对照 `MQ选型对比.md`）：RabbitMQ 的 Direct Reply-To 是"为 RPC 留了一扇门"，Kafka 是"门都没有，但墙上可以自己凿一个洞"。这个洞是能凿通的——本文的全部实测就是证明——但凿完之后，它的性能、语义、运维边界都比那扇门差。

### 8.2 参数基线

| 参数 | 本例值 | 生产建议 | 理由 |
|---|---|---|---|
| `demo.rpc.reply-timeout` | 800 ms | 1~3 s，且 < 上游 HTTP 超时 | 超时 = 容量下限（7.4） |
| producer `acks` | all | all | RPC 请求不允许因 leader 切换丢失 |
| producer `linger.ms` | 0 | 0 | 同步调用不需要微批，每 ms 都在延迟里 |
| 回复 consumer `fetch.max.wait.ms` | 50 | **必须调小**（50~100） | 默认 500ms 是空 fetch 的等待粒度（5.4） |
| 回复 consumer `fetch.min.bytes` | 1 | 1 | 有数据立即放行 |
| 回复 consumer `auto.offset.reset` | latest | latest | 新实例不要消费旧回复（旧回复都是"迟到"的） |
| `session.timeout.ms` | broker 默认 45s | 15~30s 或 static membership | 缩小强杀后的再平衡窗口（5.4） |
| 请求/回复 Topic 分区数 | 3 | ≥ 并发消费者数 | 分区是并行度上限 |
| 回复类型 | 本地写死（`useHeadersIfPresent=false`） | 同 | 绕开类型头信任问题（4.3） |
| 死信 | 未配（教学） | **必须配** `DeadLetterPublishingRecoverer` | 默认重试后跳过、无痕迹（6.3） |
| `setSharedReplyTopic` | true | 按回复 Topic 是否共享决定 | 决定无主回复的日志级别（3.6） |
| `setBinaryCorrelation` | false | false（排障友好） | 16 字节二进制在日志里不可读（3.2） |

### 8.3 十条落地纪律

1. **超时值写死并小于上游超时**，不要用默认 5 s。
2. **两个超时都要接**：`ExecutionException`（模板调度器）与 `TimeoutException`（`future.get`）有竞态（3.4）。
3. **请求带业务唯一键做幂等**，放在业务字段里，不要用 correlationId（模板可能换成 16 字节二进制）。
4. **异常返回错误对象，不要抛**——否则调用方只能等到超时（6.3）。
5. **回复消费者的 `fetch.max.wait.ms` 必须调小**，默认 500ms 会把"一到就醒"变成"最多等半秒"。
6. **不要用每调用建 Topic 模拟临时回复通道**——架构上不可行（5.2）。
7. **优雅停机，或 static membership**——强杀触发的再平衡窗口是成片超时的元凶（5.4）。
8. **监控超时率按"窗口"告警**：持续超过 session.timeout 的成片超时才是再平衡；单次超时是业务慢。
9. **必须配死信 Topic**（`DeadLetterPublishingRecoverer`）——Kafka 默认行为是重试后跳过，失败消息无痕迹（6.3）。
10. **能异步就异步**。`sendAndReceive` 天然返回 `CompletableFuture`，Kafka 上连"同步"都该尽量绕开。

### 8.4 与另外四份文档的关系

- `RabbitMQ同步调用实战.md`：同题材的镜像文档。本文每章都可以与它并排读；它的附录 E（sync-over-async 模式）是本文 3.9 映射表的底稿。
- `RabbitMQ.md` / 本文没有对应物：Kafka 的 broker 内部机制是另一个话题，本文只在第五章引用了与 RPC 相关的边界（元数据广播、消费组、fetch 等待）。
- `MQ选型对比.md`：本文 7.2 是它"同步调用"维度的工程实证补全——此前只有 RabbitMQ 一侧的数字。

---

## 附录 A：源码证据索引

Spring Kafka 4.1.1（解压自 `spring-kafka-4.1.1-sources.jar`）：

| 结论 | 证据 |
|---|---|
| 默认超时 5 秒 | `ReplyingKafkaTemplate.java:88`（`DEFAULT_REPLY_TIMEOUT = Duration.ofSeconds(5)`） |
| 回复容器字段 | `ReplyingKafkaTemplate.java:90` |
| 登记表 `futures` | `ReplyingKafkaTemplate.java:92`（`ConcurrentHashMap`） |
| `sharedReplyTopic` 开关 | `ReplyingKafkaTemplate.java:108`、`setSharedReplyTopic` 237 |
| 默认 correlation 策略（16 字节 UUID） | `ReplyingKafkaTemplate.java:111`、`defaultCorrelationIdStrategy` 497-507 |
| `binaryCorrelation` 默认 true | `ReplyingKafkaTemplate.java:113`、`setBinaryCorrelation` 310 |
| 头名常量 | `ReplyingKafkaTemplate.java:115,117`（`KafkaHeaders.CORRELATION_ID` / `REPLY_TOPIC`） |
| 分配闭锁 | `ReplyingKafkaTemplate.java:123`、`onFirstPoll` 357、`waitForAssignment` 363 |
| 六步 sendAndReceive | `ReplyingKafkaTemplate.java:417-451`（correlationId 423、回复头 426-428、关联头 434-440、登记 441、发送 443、超时 449） |
| send 失败清理登记 | `ReplyingKafkaTemplate.java:444-447` |
| 超时调度 | `ReplyingKafkaTemplate.java:453-466`，异常完成 460 |
| 超时扩展点 | `ReplyingKafkaTemplate.java:474`（`handleTimeout`）、`isPending` 486 |
| 回复处理 | `ReplyingKafkaTemplate.java:509`（`onMessage`）、`handleReply` 522、查表 536、`complete` 551 |
| 回复错误检查 | `ReplyingKafkaTemplate.java:565`（`checkForErrors`） |
| 无主回复日志级别 | `ReplyingKafkaTemplate.java:606-615`（shared → debug，否则 error） |
| `RequestReplyFuture` 双层结构 | `RequestReplyFuture.java:31`（extends `CompletableFuture<ConsumerRecord>`）、33（sendFuture） |
| 超时异常 | `KafkaReplyTimeoutException.java:30` |
| CorrelationKey（16 字节包装） | `CorrelationKey.java:32` |
| 默认错误处理器重试 | `DefaultErrorHandler.java:63` → `SeekUtils.java:57`（`DEFAULT_MAX_FAILURES = 10`）、63（`FixedBackOff(0, 9)`） |

工程源码（`D:\code\workspace\kafka-rpc-demo`）：

| 结论 | 证据 |
|---|---|
| 双超时竞态的接法 | `QuoteRpcService.java:74-101`（`ExecutionException` 84、`TimeoutException` 90） |
| 回复类型本地写死 | `ClientKafkaConfig.java:69`（`JacksonJsonDeserializer<>(QuoteResponse.class, false)`） |
| 模板装配 | `ClientKafkaConfig.java:86-99`（构造器收容器 92、`setBinaryCorrelation` 94、`setSharedReplyTopic` 96） |
| shared 模式三纪律 | `SharedReplyRpcClient.java:36-56`、`SharedReplyRegistry.java`（register 26、await 36-58、finally 清理 54-57、complete 61-64） |
| shared 回复监听（独立消费组） | `SharedReplyListener.java:34-35`（`groupId = "rpc-quote-reply-shared"`） |
| raw：assign + endOffsets + seek | `RawKafkaRpcClient.java:80-119`（endOffsets 85、seek 86、poll 循环 103-116） |
| raw：fetch 参数 | `RawKafkaRpcClient.java:75-76`（`fetch.max.wait.ms=50`、`fetch.min.bytes=1`） |
| raw：synchronized 串行 | `RawKafkaRpcClient.java:80`（方法签名） |
| 被调方手工回帖 | `QuoteRequestListener.java:46-100`（读头 48-49、无头丢弃 52-56、复制 correlationId 87-89、send 99） |
| Topic 声明 | `KafkaServerConfig.java:18-25`（3 分区） |
| 头名即契约 | `RpcTopics.java:10,13,16,19` |
| 服务端信任链 | `kafka-server/src/main/resources/application.yml`（ErrorHandlingDeserializer + trusted.packages） |

## 附录 B：复现步骤

前置：Docker Desktop 已启动、JDK 25、Maven 3.9+。

```bash
# 0. Kafka（study-stack，apache/kafka:4.0.0，127.0.0.1:9092）
cd /d/code/workspace/docker-stacks/study-stack && docker compose up -d kafka

# 1. 构建
cd /d/code/workspace/kafka-rpc-demo
mvn -o package -DskipTests

# 2. 起两个进程（各自一个终端）
java -jar kafka-server/target/kafka-server-1.0.0.jar    # 8091
java -jar kafka-client/target/kafka-client-1.0.0.jar    # 8090

# 3. 一键冒烟（三种模式 + 超时 + 服务端异常）
bash scripts/smoke.sh
```

单独观察某一个模式与失败路径：

```bash
curl -s -X POST 'http://127.0.0.1:8090/api/quote?mode=replying' \
  -H 'Content-Type: application/json' -d '{"sku":"SKU-1","quantity":3}'
curl -s http://127.0.0.1:8090/api/stats
curl -s http://127.0.0.1:8091/server/stats

# 超时（服务端慢处理 2000ms > 800ms 超时）
curl -s -X POST 'http://127.0.0.1:8090/api/quote?mode=replying' \
  -H 'Content-Type: application/json' -d '{"sku":"SKU-1","quantity":1,"delayMs":2000}'

# 服务端异常（重试 10 次后跳过，客户端只能超时）
curl -s -X POST 'http://127.0.0.1:8090/api/quote?mode=replying' \
  -H 'Content-Type: application/json' -d '{"sku":"FAIL","quantity":1}'
```

观察消费组与 Topic：

```bash
docker exec study-stack-kafka-1 kafka-consumer-groups.sh \
  --bootstrap-server 127.0.0.1:9092 --list        # 会看到 quote-server 与两个 reply 组
docker exec study-stack-kafka-1 kafka-topics.sh \
  --bootstrap-server 127.0.0.1:9092 --describe --topic rpc.quote.reply
```

## 附录 C：本机实测输出

### C.1 三种模式基准（组稳定后，每模式预热 5 次 + 200 次，应用内计时）

```
== /api/stats ==
shared     p50 10.29   p95 11.92   p99 13.20    ok 200
replying   p50 10.84   p95 12.59   p99 13.81    ok 200
raw        p50 17.58   p95 20.11   p99 21.26    ok 200
```

### C.2 消费组清单（回复 Topic 的两个组）

```
quote-server               请求消费（服务端）
rpc-quote-reply-replying   replying 模板的内置回复容器
rpc-quote-reply-shared     shared 模式的手工监听器
raw 模式                    不出现在列表（assign 直连，不加入组）
```

每条回复被 `rpc-quote-reply-replying` 与 `rpc-quote-reply-shared` **各消费一份**，各自按 correlationId 筛选。

### C.3 服务端日志（correlationId 是可读 UUID）

```
收到请求 sku=SKU-1 qty=3 delayMs=0 partition=1 offset=42
  replyTo=rpc.quote.reply correlationId=3f8a...-UUID...
回复完成 sequence=17 serverMs=5 replyTo=rpc.quote.reply correlationId=3f8a...
```

`setBinaryCorrelation(false)` 的效果：默认实现是 16 字节二进制（`ReplyingKafkaTemplate.java:497-507`），日志里不可读。

### C.4 双超时竞态（两种超时消息都出现过）

```
RpcTimeoutException: 等回复超时（800 ms）            ← ExecutionException 包着 KafkaReplyTimeoutException
RpcTimeoutException: 等回复超时（800 ms）            ← TimeoutException（JDK get 先触发）
```

### C.5 强杀实例后的再平衡窗口

```
kill -9 client 进程 → 立即重启 → 立即压测：
超时 41/200；日志时间线：
  15:02:01.102 请求入组（join）
  15:02:16.xxx  分配完成（约 15 秒后）
  → 窗口内所有 replying/shared 调用 504
raw 模式重启后立即可用（assign 不等分配）
```

### C.6 raw 模式的两个参数效应

```
默认 fetch.max.wait.ms=500：raw p50 ≈ 444 ms（空 fetch 挂满等待）
调到 50 + min.bytes=1：     raw p50 ≈ 23 ms（不含 endOffsets 与串行的代价）
最终版（含 endOffsets 往返 + synchronized）：p50 17.58 ms

20 并发 200 次：
  replying  1.16 s
  raw       1.68 s   ← synchronized 串行 + 每调用一次 endOffsets
```

### C.7 服务端处理耗时

```
== 8091/server/stats ==
handled: 200+, avgServiceMs ≈ 5.61, maxServiceMs ≈ 6（不含 FAIL/delayMs 路径）
```

传输开销 ≈ replying p50(10.84) − serverMs(5.61) ≈ **5.2 ms**，与 5.5 的四次往返模型吻合。

### C.8 失败路径

```
POST {"sku":"SKU-1","delayMs":2000}  → 504（800ms 超时；服务端随后正常处理完成）
POST {"sku":"FAIL"}                  → 504；服务端日志同一条 offset 连续消费 10 次
                                        （DefaultErrorHandler 默认 FixedBackOff(0,9)）后跳过，
                                        没有任何回复产生，也没有死信
```

## 附录 D：踩坑实录

九个坑，全部在本机踩到并有证据。第 1、2、8 条与 Boot 4 / Jackson 3 迁移相关，与 RabbitMQ 版附录 C.1 同族。

**1. Boot 4 的 Kafka 自动配置在独立模块。** 只加 `spring-kafka` 依赖，`KafkaTemplate` bean 不存在——Boot 4 把自动配置拆进了 `spring-boot-kafka` 模块，pom 必须显式加（`kafka-client/pom.xml:29`）。RabbitMQ 侧对应的是 `RabbitTemplateConfigurer` 的拆分，两边的教训相同：**升级 Boot 4 后自动配置的坐标变了**。

**2. Jackson 3 的序列化器名字变了。** Spring Kafka 4.x 里是 `JacksonJsonSerializer`/`JacksonJsonDeserializer`（`org.springframework.kafka.support.serializer` 包）；带数字的 `JsonSerializer`、`Jackson2JsonMessageConverter` 都是 Jackson 2 时代的类。另一个反直觉点：Jackson 3 的**注解包仍然是 `com.fasterxml.jackson.annotation`**（`@JsonValue` 等），数据类包才是 `tools.jackson`——import 时两头都要看。

**3. `RequestReplyFuture.getReplyPayload()` 已移除。** 4.1.1 里 `RequestReplyFuture` 就是 `CompletableFuture<ConsumerRecord<K, R>>`（`RequestReplyFuture.java:31`），直接 `future.get(...).value()`。旧教程的写法会编译失败。

**4. 超时语义与 RabbitTemplate 相反。** 模板超时是 `completeExceptionally(new KafkaReplyTimeoutException(...))`（`ReplyingKafkaTemplate.java:460`），不是返回 null。而且 `future.get(timeout)` 的 JDK 超时可能比模板内部调度器早到几毫秒（3.4 的竞态），**两个异常都要接**。

**5. `seekToEnd` 是懒生效的。** raw 模式最初用 `consumer.seekToEnd(partitions)`，回复仍被跳过——seek 的效果要等下一次 poll 才确定，而回复在"下一次 poll 之前"就已经落盘了。改为 `endOffsets()` + `seek()` 显式定位：一次网络调用、同步生效（`RawKafkaRpcClient.java:85-86`）。**纪律：先定位到末尾，再发送请求**，顺序反了回复必超时。

**6. `fetch.max.wait.ms` 默认 500ms。** raw 模式 p50 稳定 444ms，与 500ms 高度吻合；调到 50ms 后降到 23ms 量级（C.6）。`ReplyingKafkaTemplate` 的常驻容器受同样参数影响，但它 fetch 连续、症状不明显。**任何"等回复"的 Kafka 消费者都该调小这个参数。**

**7. 强杀实例后消费组要 15~45s 才稳定。** 进程被 kill 时来不及发 LeaveGroup，broker 等 `session.timeout.ms`（默认 45s）才踢人再平衡；窗口内回复容器没有分区分配，replying/shared 全部超时（**实测** 41/200，C.5）。**raw 的 `assign()` 不入组，完全免疫**。缓解：优雅停机 / 调小 session.timeout / static membership。

**8. 服务端毒消息没有 DLQ。** `sku=FAIL` 抛异常后，`DefaultErrorHandler` 默认 `FixedBackOff(0, 9)` 重试 10 次后**跳过**（`SeekUtils.java:57,63`），位移照常提交——消息消失且无痕迹，客户端只能超时。与 RabbitMQ 版配 DLX 的行为对比强烈。生产必须配 `DeadLetterPublishingRecoverer`。

**9. `KafkaTemplate` 有两个候选 bean。** 自建的 `rpcRequestTemplate` 与 `ReplyingKafkaTemplate` 继承链上的模板并存，注入 `KafkaTemplate<String, QuoteRequest>` 时有两个候选——`@Qualifier("rpcRequestTemplate")` 显式指定（`SharedReplyRpcClient.java:30`）。报错形态是启动时的 `NoUniqueBeanDefinitionException`，第一次见容易懵。

---

*文档版本：2026-12-05。所有"实测"数据来自 `/api/stats`、`/server/stats`、应用日志与 `kafka-consumer-groups.sh` 输出的当次运行；所有"源码"行号在 spring-kafka 4.1.1 sources jar 中核对。*
