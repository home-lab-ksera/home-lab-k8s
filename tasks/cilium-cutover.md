# 稼働中のクラスタを Cilium に切り替える

Flannel・kube-proxy・kube-network-policies を Cilium に置き換える PR は、マージした時点で ArgoCD が Cilium を入れ始めます。
Flannel の Application には finalizer が無いので、Flannel の DaemonSet は残り、しばらく同居します。マージから下の手順の最後までが切り替えです。
全アプリが 15〜30 分ほど止まります。終わったらこのファイルを消します。

コマンドは control-plane（`k8suser@192.168.122.10`）で実行します。

## マージの前

```bash
# kubeadm upgrade が kube-proxy を入れ直さないようにする（Terraform の ClusterConfiguration と同じ）
kubectl -n kube-system get cm kubeadm-config -o jsonpath='{.data.ClusterConfiguration}' > /tmp/cc.yaml
grep -q '^proxy:' /tmp/cc.yaml || printf 'proxy:\n  disabled: true\n' >> /tmp/cc.yaml
kubectl -n kube-system create cm kubeadm-config --from-file=ClusterConfiguration=/tmp/cc.yaml --dry-run=client -o yaml | kubectl apply -f -
```

## マージの後

1. Application `cilium` が Synced になり、`kubectl -n kube-system rollout status ds/cilium` が終わるのを待つ。
   Application `flannel` と `kube-network-policies` は消える（kube-network-policies の DaemonSet も消える）。
2. Flannel と kube-proxy を消す。

   ```bash
   kubectl delete ns kube-flannel
   kubectl delete clusterrolebinding flannel; kubectl delete clusterrole flannel
   kubectl -n kube-system delete ds kube-proxy
   kubectl -n kube-system delete cm kube-proxy
   ```

3. worker、control-plane の順に `sudo reboot` し、それぞれ Ready になるのを待つ。
   再起動で Flannel の `flannel.1`・`cni0` と kube-proxy の iptables の規則が消え、Pod が Cilium の IP で作り直される。
4. 確かめる。
   - `kubectl -n kube-system exec ds/cilium -- cilium-dbg status`（両ノード）、KubeProxyReplacement が True
   - 全 Pod が Running、全 Application が Synced / Healthy（oci-always-free は Progressing が平常）
   - 各 URL（dashboard、ArgoCD、Grafana、Harbor への push）、Tailscale 経由のアクセス
   - NetworkPolicy の拒否（sandbox の Pod から許可していない宛先に接続して止まる）と `hubble observe --verdict DROPPED`
   - hitomi → RSSHub（Gateway VIP 経由）、nature-remo → Remo 本体、home-camera の録画（19:00〜）
   - `kubectl top pods -n kube-system` で Cilium のメモリ

## 切り戻し

1. PR を revert する（`cilium` の Application には finalizer が無いので Cilium は残る）。
2. Cilium を消す: `kubectl -n kube-system delete ds cilium deploy cilium-operator cm cilium-config`。
   各ノードで `/etc/cni/net.d/05-cilium.conflist` を消し、`10-flannel.conflist.cilium_bak` を `10-flannel.conflist` に戻す。
3. kubeadm-config の `proxy.disabled` を消し、`sudo kubeadm init phase addon kube-proxy --config <ClusterConfiguration>` で kube-proxy を戻す。
4. 両ノードを再起動する。
