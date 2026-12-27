# Phase 2: VM の変数定義。Kubernetes と Talos の版は repo 直下のファイルから読む。

variable "control_plane_ip" {
  description = "Control PlaneのIPアドレス"
  type        = string
  default     = "192.168.122.10"
}

# key はノード名。2VM 構成（control-plane と worker 1 台）では k8s-worker2 だけを置く。
# 名前を詰めて k8s-worker1 にしないのは、local-path の PV が k8s-worker2 にノード固定されているため。
variable "workers" {
  description = "Worker Node の定義（key: ノード名）"
  type = map(object({
    ip     = string
    memory = number # MiB
    vcpu   = number
  }))
  default = {
    "k8s-worker2" = { ip = "192.168.122.12", memory = 8192, vcpu = 4 }
  }
}

variable "network_gateway" {
  description = "ネットワークゲートウェイ"
  type        = string
  default     = "192.168.122.1"
}

# VM仕様設定
# ホスト（N100 4コア / 15GiB）に対し VM 合計が物理メモリを超えないようにする。
# control-plane は workload も載せるため 5GiB。詳細は docs/nodes.md。
variable "control_plane_memory" {
  description = "Control PlaneのメモリサイズMB"
  type        = number
  default     = 5120 # 5GB
}

variable "control_plane_vcpu" {
  description = "Control PlaneのvCPU数"
  type        = number
  default     = 2
}
