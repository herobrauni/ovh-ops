{{- $version := (.Node.RuntimeData.TalosVersion | default .TalosVersion) -}}
{{- if semverCompare ">= 1.15.0-0" $version }}
apiVersion: v1alpha1
kind: EtcdMemberConfig
extraArgs:
  # Expose etcd metrics for kube-prometheus-stack (kube-etcd job scrapes
  # <node-ip>:2381/metrics); without this etcd binds metrics to localhost
  # only and all etcd targets go down (TargetDown / etcdMembersDown alerts)
  listen-metrics-urls: http://0.0.0.0:2381
advertisedSubnets:
  - 10.10.8.0/24
{{- else }}
cluster:
  etcd:
    extraArgs:
      # Expose etcd metrics for kube-prometheus-stack (kube-etcd job scrapes
      # <node-ip>:2381/metrics); without this etcd binds metrics to localhost
      # only and all etcd targets go down (TargetDown / etcdMembersDown alerts)
      listen-metrics-urls: http://0.0.0.0:2381
    advertisedSubnets:
      - 10.10.8.0/24
{{- end }}
