Name: third.rpc
ListenOn: 0.0.0.0:18070
Mode: pro
Etcd:
  Hosts:
    - ${ETCD_ADDR}
  Key: third.rpc

Log:
  ServiceName: third.rpc
  Stat: false
  Mode: console
  Encoding: plain
  Level: info

Prometheus:
  Host: 0.0.0.0
  Port: 28070
  Path: /metrics

# RustFS / S3 兼容对象存储。
# 预签名 URL 由 Endpoint 参与签名，因此 Endpoint 必须是浏览器可达的 https 域名，
# 且 Nginx 的 files 子域必须保留 Host、不能改写路径。PublicEndpoint 用于 public/ 稳定地址。
RustFS:
  Endpoint: "${S3_ENDPOINT}"
  PublicEndpoint: "${S3_PUBLIC_ENDPOINT}"
  AccessKey: "${S3_ACCESS_KEY}"
  SecretKey: "${S3_SECRET_KEY}"
  Region: "us-east-1"
  Bucket: "${S3_BUCKET}"
  UsePathStyle: true
  PresignExpire: "1h"
