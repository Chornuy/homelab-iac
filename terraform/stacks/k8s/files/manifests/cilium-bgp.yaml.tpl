# Cilium BGP control plane + LoadBalancer IP pool.
# Rendered by Terraform from stacks/k8s/main.tf and applied by
# k8s-bootstrap.sh on the first control plane node.
apiVersion: cilium.io/v2
kind: CiliumBGPPeerConfig
metadata:
  name: cilium-peer
spec:
  timers:
    holdTimeSeconds: ${bgp_hold_time}
    keepAliveTimeSeconds: ${bgp_keepalive_time}
  ebgpMultihop: 2
  gracefulRestart:
    enabled: true
    restartTimeSeconds: 120
  families:
    - afi: ipv4
      safi: unicast
      advertisements:
        matchLabels:
          advertise: "bgp"
---
apiVersion: cilium.io/v2
kind: CiliumBGPClusterConfig
metadata:
  name: mikrotik-cluster-peering
spec:
  nodeSelector:
    matchLabels:
      node-role.kubernetes.io/control-plane: ""
  bgpInstances:
    - name: "64512"
      localASN: ${bgp_local_asn}
      peers:
        - name: "mikrotik-router"
          peerASN: ${bgp_peer_asn}
          peerAddress: ${bgp_peer_ip}
          peerConfigRef:
            name: "cilium-peer"
---
apiVersion: cilium.io/v2
kind: CiliumBGPAdvertisement
metadata:
  name: bgp-advertisements
  labels:
    advertise: bgp
spec:
  advertisements:
    - advertisementType: "Service"
      service:
        addresses:
          - LoadBalancerIP
      selector:
        matchLabels:
          io.cilium/bgp-advertisement: "true"
---
apiVersion: cilium.io/v2
kind: CiliumLoadBalancerIPPool
metadata:
  name: main-pool
spec:
  blocks:
    - cidr: ${k8s_lb_cidr}
