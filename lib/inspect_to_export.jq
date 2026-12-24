# Normalize `docker inspect` JSON into the canonical export record consumed by
# export_to_compose.sh. Synology exports already have that shape and pass through.
def octal: if . < 8 then tostring else ((. / 8 | floor) | octal) + (. % 8 | tostring) end;
def set: . != null and . != 0 and . != "" and . != false;
def docker_inspect_to_export:
  . as $c
  | (.Name | ltrimstr("/")) as $name
  | ((.Id // "") | .[0:12]) as $short_id
  | {
    name: (.Name | ltrimstr("/")),
    container_id: ((.Id // "") | .[0:12]),
    image: .Config.Image,
    cmd: .Config.Cmd,
    entrypoint: .Config.Entrypoint,
    enable_restart_policy: ((.HostConfig.RestartPolicy.Name // "no") != "no"),
    restart_policy: (.HostConfig.RestartPolicy.Name // "no"),
    restart_maximum_retry_count: (.HostConfig.RestartPolicy.MaximumRetryCount // 0),
    network_mode: (if .HostConfig.NetworkMode == "default" and ((.NetworkSettings.Networks // {}) | keys) == ["bridge"] then "bridge" else .HostConfig.NetworkMode end),
    use_host_network: (.HostConfig.NetworkMode == "host"),
    network: ((.NetworkSettings.Networks // {}) | to_entries | map({
        name: .key,
        ipv4_address: (.value.IPAMConfig.IPv4Address // ""),
        ipv6_address: (.value.IPAMConfig.IPv6Address // ""),
        link_local_ips: (.value.IPAMConfig.LinkLocalIPs // []),
        aliases: ((.value.Aliases // []) | map(select(. != $name and . != $short_id)) | unique)
      })),
    env_variables: ((.Config.Env // []) | map(if contains("=") then {key: split("=")[0], value: sub("^[^=]*="; "")} else {key: ., value: ""} end)),
    port_bindings: (((.HostConfig.PortBindings // {}) | to_entries | map(. as $entry | (.value // [{}]) | map({
        container_port: ($entry.key | split("/")[0] | tonumber),
        type: ($entry.key | split("/")[1] // "tcp"),
        host_port: (.HostPort // ""),
        host_ip: (.HostIp // "")
      }))) | add // []),
    volume_bindings: ((.Mounts // []) | map(select(.Type != "tmpfs") | {
        host_volume_file: (if .Type == "volume" then .Name else .Source end),
        named_volume: (.Type == "volume"),
        anonymous_volume: (.Type == "volume" and (.Name | test("^[0-9a-f]{64}$"))),
        absolute_host_path: (.Type == "bind"),
        mount_point: .Destination,
        type: (if .RW == false then "ro" else "rw" end),
        options: (.Type as $type | ((.Mode // "") | split(",") | map(select(. == "nocopy" or ($type == "bind" and (. == "z" or . == "Z")))))
          + (if $type == "bind" and ((.Propagation // "") | . != "" and . != "rprivate") then [.Propagation] else [] end))
      })),
    tmpfs: (((.HostConfig.Tmpfs // {}) | to_entries | map(.key + (if .value == "" then "" else ":" + .value end)))
      + ((.Mounts // []) | map(select(.Type == "tmpfs") | . as $mount
        | select((($c.HostConfig.Tmpfs // {}) | has($mount.Destination)) | not)
        | (($c.HostConfig.Mounts // []) | map(select(.Type == "tmpfs" and .Target == $mount.Destination)) | .[0].TmpfsOptions // {}) as $options
        | ([(if .RW == false then "ro" else empty end),
            (if ($options.SizeBytes // 0) > 0 then "size=\($options.SizeBytes)" else empty end),
            (if ($options.Mode // 0) > 0 then "mode=\($options.Mode | octal)" else empty end)] | join(",")) as $flags
        | .Destination + (if $flags == "" then "" else ":" + $flags end)))),
    labels: (.Config.Labels // {}),
    CapAdd: (.HostConfig.CapAdd // []),
    CapDrop: (.HostConfig.CapDrop // []),
    devices: ((.HostConfig.Devices // []) | map({path_on_host: .PathOnHost, path_in_container: .PathInContainer, cgroup_permissions: .CgroupPermissions})),
    privileged: (.HostConfig.Privileged // false),
    tty: (.Config.Tty // false),
    stdin_open: (.Config.OpenStdin // false),
    hostname: (.Config.Hostname // ""),
    domainname: (.Config.Domainname // ""),
    user: (.Config.User // ""),
    working_dir: (.Config.WorkingDir // ""),
    memory_limit: (.HostConfig.Memory // 0),
    shm_size: (.HostConfig.ShmSize // null),
    read_only: (.HostConfig.ReadonlyRootfs // false),
    oom_kill_disable: (.HostConfig.OomKillDisable // null),
    runtime: (.HostConfig.Runtime // null),
    uts: (.HostConfig.UtsMode // null),
    ipc: (.HostConfig.IpcMode // null),
    pid: (.HostConfig.PidMode // null),
    cgroupns: (.HostConfig.CgroupnsMode // null),
    userns: (.HostConfig.UsernsMode // null),
    stop_signal: (.Config.StopSignal // null),
    stop_timeout: (.Config.StopTimeout // null),
    healthcheck: (.Config.Healthcheck // null),
    security_opt: (.HostConfig.SecurityOpt // []),
    dns: (.HostConfig.Dns // []),
    dns_search: (.HostConfig.DnsSearch // []),
    extra_hosts: (.HostConfig.ExtraHosts // []),
    group_add: (.HostConfig.GroupAdd // []),
    links: (((.HostConfig.Links // []) | map(ltrimstr("/") | split(":") | .[0] + ":" + (.[1] | split("/") | last)))
      + ((.NetworkSettings.Networks // {}) | map(.Links // []) | add // []) | unique),
    settings: ({
        init: .HostConfig.Init,
        cpus: ((.HostConfig.NanoCpus // 0) / 1000000000),
        cpu_shares: .HostConfig.CpuShares,
        cpu_quota: .HostConfig.CpuQuota,
        cpu_period: .HostConfig.CpuPeriod,
        cpuset: .HostConfig.CpusetCpus,
        pids_limit: (.HostConfig.PidsLimit | if . == -1 then null else . end),
        mem_reservation: .HostConfig.MemoryReservation,
        memswap_limit: (if .HostConfig.MemorySwap == 2 * (.HostConfig.Memory // 0) then null else .HostConfig.MemorySwap end),
        mem_swappiness: (.HostConfig.MemorySwappiness | if . == -1 then null else . end),
        oom_score_adj: .HostConfig.OomScoreAdj,
        cgroup_parent: .HostConfig.CgroupParent,
        mac_address: .Config.MacAddress,
        device_cgroup_rules: (.HostConfig.DeviceCgroupRules // [] | if . == [] then null else . end),
        annotations: (.HostConfig.Annotations // {} | if . == {} then null else . end)
      } | with_entries(select(.value | set))),
    gpu_devices: ((.HostConfig.DeviceRequests // []) | map(
        {capabilities: ((.Capabilities // []) | .[0] // ["gpu"])}
        + (if (.Driver // "") != "" then {driver: .Driver} else {} end)
        + (if ((.DeviceIDs // []) | length) > 0 then {device_ids: .DeviceIDs}
           else {count: (if .Count == -1 then "all" else .Count end)} end)
        + (if ((.Options // {}) | length) > 0 then {options: .Options} else {} end))),
    unsupported: ([
        (if .HostConfig.PublishAllPorts then "publish-all ports (docker run -P)" else empty end),
        (if .HostConfig.CpusetMems | set then "cpuset-mems" else empty end),
        (if (.HostConfig.CpuRealtimePeriod | set) or (.HostConfig.CpuRealtimeRuntime | set) then "realtime CPU limits" else empty end),
        (if (.HostConfig.BlkioWeight | set) or ([.HostConfig | .BlkioWeightDevice, .BlkioDeviceReadBps, .BlkioDeviceWriteBps, .BlkioDeviceReadIOps, .BlkioDeviceWriteIOps | . // [] | length] | add > 0) then "block I/O limits" else empty end),
        (if (.HostConfig.Mounts // []) | any(.VolumeOptions.Subpath | set) then "volume subpath (the whole volume would be mounted)" else empty end),
        ((.NetworkSettings.Networks // {}) | to_entries[] | select((.value.DriverOpts // {} | length) > 0 or (.value.GwPriority | set)) | "driver options or gateway priority on network \(.key)")
      ]),
    sysctls: (.HostConfig.Sysctls // {}),
    storage_opt: (.HostConfig.StorageOpt // {}),
    ulimits: ((.HostConfig.Ulimits // []) | map({name: .Name, soft: .Soft, hard: .Hard})),
    inspect_source: true
  };
(if type == "array" then .[0] else . end)
| if has("Config") and has("HostConfig") then docker_inspect_to_export else . end
