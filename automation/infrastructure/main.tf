# Phase 2: libvirt の VM を作る。ゲスト OS は Talos Linux（nocloud イメージ）。
# machine config は clean-and-deploy.sh が .talos/ に生成する（controlplane-k8s-control-plane.yaml と worker.yaml）。
# クラスタの初期化（bootstrap）と Cilium の導入は talos-bootstrap.sh が行う。

terraform {
  required_version = ">= 1.0"
  required_providers {
    libvirt = {
      source  = "dmacvicar/libvirt"
      version = "~> 0.7.0"
    }
    random = {
      source  = "hashicorp/random"
      version = "~> 3.1"
    }
  }
}

locals {
  # 作り直したときも稼働中と同じ版で立ち上げる（Tuppr の CR が版の正本）
  talos_version      = yamldecode(file("${path.module}/../../manifests/platform/tuppr/talos-upgrade.yaml")).spec.talos.version
  kubernetes_version = yamldecode(file("${path.module}/../../manifests/platform/tuppr/kubernetes-upgrade.yaml")).spec.kubernetes.version
  # 公式の Image Factory の vanilla schematic（拡張なし）。installer と同じ ID を使う。
  talos_schematic_id = "376567988ad370138ad8b2698212367b8edcb69b5fd68c80be1f2ec7d603b4ba"
  talos_image_url    = "https://factory.talos.dev/image/${local.talos_schematic_id}/${local.talos_version}/nocloud-amd64.qcow2"

  # key はホスト名。NoCloud の meta-data と network-config に使う。
  node_ips = merge(
    { "k8s-control-plane" = var.control_plane_ip },
    { for name, worker in var.workers : name => worker.ip }
  )
  # VM の NIC の MAC を IP の最後のオクテットから固定する。Talos の network-config は MAC で NIC を選ぶ。
  node_macs = {
    for name, ip in local.node_ips :
    name => "52:54:00:12:22:${format("%02x", parseint(split(".", ip)[3], 10))}"
  }
}

# ランダムIDでユニークなリソース名を生成
resource "random_id" "cluster" {
  byte_length = 4
}

# libvirt provider設定
provider "libvirt" {
  uri = "qemu:///system"
}

# Talos Linux の nocloud イメージ（ディスクに Talos が入っている）
resource "libvirt_volume" "talos_base" {
  name   = "talos-base-${random_id.cluster.hex}.qcow2"
  source = local.talos_image_url
  pool   = "default"
  format = "qcow2"
}

# Control Plane VM用ディスク
resource "libvirt_volume" "control_plane_disk" {
  name           = "k8s-control-plane-${random_id.cluster.hex}.qcow2"
  base_volume_id = libvirt_volume.talos_base.id
  pool           = "default"
  size           = 53687091200 # 50GB
}

# Worker Node ディスク
resource "libvirt_volume" "worker_disk" {
  for_each       = var.workers
  name           = "${each.key}-${random_id.cluster.hex}.qcow2"
  base_volume_id = libvirt_volume.talos_base.id
  pool           = "default"
  # 動画spool（最大5GiB + 空き4GiB）とpublish runnerの一時領域を確保する。
  size = 64424509440 # 60GiB。既存VMの拡張は docs/nodes.md を参照。
}

# NoCloud の seed（cidata）に machine config と network-config を入れる。Talos が初回起動で読む。
resource "libvirt_cloudinit_disk" "control_plane_init" {
  name           = "k8s-control-plane-init-${random_id.cluster.hex}.iso"
  pool           = "default"
  user_data      = file("${path.module}/.talos/controlplane-k8s-control-plane.yaml")
  meta_data      = "local-hostname: k8s-control-plane\ninstance-id: k8s-control-plane-${random_id.cluster.hex}\n"
  network_config = templatefile("${path.module}/cloud-init/network-config.yaml", {
    ip_address  = var.control_plane_ip
    gateway     = var.network_gateway
    mac_address = local.node_macs["k8s-control-plane"]
  })
}

resource "libvirt_cloudinit_disk" "worker_init" {
  for_each       = var.workers
  name           = "${each.key}-init-${random_id.cluster.hex}.iso"
  pool           = "default"
  user_data      = file("${path.module}/.talos/worker-${each.key}.yaml")
  meta_data      = "local-hostname: ${each.key}\ninstance-id: ${each.key}-${random_id.cluster.hex}\n"
  network_config = templatefile("${path.module}/cloud-init/network-config.yaml", {
    ip_address  = each.value.ip
    gateway     = var.network_gateway
    mac_address = local.node_macs[each.key]
  })
}

# Control Plane VM
resource "libvirt_domain" "control_plane" {
  name   = "k8s-control-plane-${random_id.cluster.hex}"
  memory = var.control_plane_memory
  vcpu   = var.control_plane_vcpu

  # x86-64-v2 を満たす CPU を公開する。host-passthrough は現行ホストで不安定なため使わない。
  cpu {
    mode = "host-model"
  }

  # libvirt は起動時に host-model を具体的な CPU モデルへ展開し、mode を custom として返す。
  # 毎回の plan で差分にならないよう比較から外す。
  lifecycle {
    ignore_changes = [cpu]
  }

  # provider が持たない libvirt 設定（memballoon の free page reporting）を補う。
  xml {
    xslt = file("${path.module}/libvirt-domain.xsl")
  }

  cloudinit = libvirt_cloudinit_disk.control_plane_init.id

  network_interface {
    network_name   = "default"
    mac            = local.node_macs["k8s-control-plane"]
    wait_for_lease = false
  }

  disk {
    volume_id = libvirt_volume.control_plane_disk.id
  }

  console {
    type        = "pty"
    target_port = "0"
    target_type = "serial"
  }

  graphics {
    type        = "spice"
    listen_type = "address"
    autoport    = true
  }
}

# Worker Node VMs
resource "libvirt_domain" "worker" {
  for_each = var.workers
  name     = "${each.key}-${random_id.cluster.hex}"
  memory   = each.value.memory
  vcpu     = each.value.vcpu

  cpu {
    mode = "host-model"
  }

  lifecycle {
    ignore_changes = [cpu]
  }

  xml {
    xslt = file("${path.module}/libvirt-domain.xsl")
  }

  cloudinit = libvirt_cloudinit_disk.worker_init[each.key].id

  network_interface {
    network_name   = "default"
    mac            = local.node_macs[each.key]
    wait_for_lease = false
  }

  disk {
    volume_id = libvirt_volume.worker_disk[each.key].id
  }

  console {
    type        = "pty"
    target_port = "0"
    target_type = "serial"
  }

  graphics {
    type        = "spice"
    listen_type = "address"
    autoport    = true
  }
}
