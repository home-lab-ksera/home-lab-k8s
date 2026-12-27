# Phase 2: 出力値定義

output "cluster_id" {
  description = "クラスターの一意ID"
  value       = random_id.cluster.hex
}

output "control_plane_ip" {
  description = "Control PlaneのIPアドレス"
  value       = var.control_plane_ip
}

output "worker_ips" {
  description = "Worker NodeのIPアドレス一覧"
  value       = { for name, worker in var.workers : name => worker.ip }
}

output "vm_names" {
  description = "作成されたVM名"
  value = {
    control_plane = libvirt_domain.control_plane.name
    workers       = [for domain in libvirt_domain.worker : domain.name]
  }
}

output "cluster_endpoint" {
  description = "Kubernetesクラスターエンドポイント"
  value       = "${var.control_plane_ip}:6443"
}

output "deployment_summary" {
  description = "デプロイメント完了情報"
  value = {
    cluster_name       = "k8s-cluster-${random_id.cluster.hex}"
    talos_version      = local.talos_version
    kubernetes_version = local.kubernetes_version
    nodes_total        = 1 + length(var.workers)
    control_plane_ip   = var.control_plane_ip
    worker_ips         = [for worker in var.workers : worker.ip]
  }
}
