Name: msg.rpc
ListenOn: 0.0.0.0:18040
Mode: pro
Etcd:
  Hosts:
    - ${ETCD_ADDR}
  Key: msg.rpc

Log:
  ServiceName: msg.rpc
  Stat: false
  Mode: console
  Encoding: plain
  Level: info

Prometheus:
  Host: 0.0.0.0
  Port: 28040
  Path: /metrics
# 链路追踪：服务间调用默认 1.0，但 go-zero 用的是 ParentBased 采样，
# 实际是否记录跟随上游（im-api 采到的那 10% 才会落库）。
Telemetry:
  Name: msg.rpc
  Endpoint: ${OTEL_ENDPOINT}
  Batcher: otlpgrpc
  Sampler: ${OTEL_SAMPLER_RPC}

Redis:
  Host: ${REDIS_ADDR}
  Pass: "${REDIS_PASSWORD}"
  Key: msg.redis

LocalCacheConf:
  Expire: 5m
  Limit: 1000
  Name: msg-cache
  Topic: msg-cache-topic

Mongo:
  Uri: "${MONGO_URI}"
  Database: goim
  EnableCache: false

MsgTransferProducer:
  Brokers:
    - ${KAFKA_BROKERS}
  Topic: msg-transfer-topic
  GroupID: msg-transfer-group
  # 攒批参数：kafka-go 默认 BatchTimeout=1s，send_msg 会固定多等约 1s。
  # 调小 BatchTimeout 换低延迟，BatchSize/BatchBytes 决定高并发下的吞吐上限。
  BatchSize: ${KAFKA_PRODUCER_BATCH_SIZE}
  BatchTimeout: ${KAFKA_PRODUCER_BATCH_TIMEOUT}
  BatchBytes: ${KAFKA_PRODUCER_BATCH_BYTES}

# 用户消息同步落库成功后投递（携带 seq），im-push 消费下发
MsgPushProducer:
  Brokers:
    - ${KAFKA_BROKERS}
  Topic: msg-push-topic
  GroupID: msg-push-group
  BatchSize: ${KAFKA_PRODUCER_BATCH_SIZE}
  BatchTimeout: ${KAFKA_PRODUCER_BATCH_TIMEOUT}
  BatchBytes: ${KAFKA_PRODUCER_BATCH_BYTES}

SendMsgNeedRelationVerify: false

UserRpc:
  Etcd:
    Hosts:
      - ${ETCD_ADDR}
    Key: user.rpc
  Stub: false
  EnableCache: false

ConvRpc:
  Etcd:
    Hosts:
      - ${ETCD_ADDR}
    Key: conversation.rpc
  Stub: false
  EnableCache: false

RelationRpc:
  Etcd:
    Hosts:
      - ${ETCD_ADDR}
    Key: relation.rpc
  Stub: false
  EnableCache: false

GroupRpc:
  Etcd:
    Hosts:
      - ${ETCD_ADDR}
    Key: group.rpc
  Stub: false
  EnableCache: false

MsgRpc:
  Etcd:
    Hosts:
      - ${ETCD_ADDR}
    Key: msg.rpc
  Stub: false
  EnableCache: false
