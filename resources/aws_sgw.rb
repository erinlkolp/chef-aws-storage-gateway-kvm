# To learn more about Custom Resources, see https://docs.chef.io/custom_resources.html
unified_mode true
provides :aws_sgw

# Fix #6: Validate aws_partition against an allowed list; add range callbacks for
# numeric properties so invalid values are caught at compile time, not silently used.
property :aws_partition,     String,  default: 'commercial',
                             equal_to: %w(commercial govcloud)
property :cpu_allocation,    Integer, default: 2,
                             callbacks: { 'must be between 1 and 64' => ->(v) { v.between?(1, 64) } }
property :mem_allocation,    Integer, default: 16384,
                             callbacks: { 'must be between 1024 and 131072 MiB' => ->(v) { v.between?(1024, 131_072) } }
property :primary_disk,      Integer, default: 80,
                             callbacks: { 'must be between 1 and 16384 GiB' => ->(v) { v.between?(1, 16_384) } }
property :cache_disk,        Integer, default: 160,
                             callbacks: { 'must be between 1 and 16384 GiB' => ->(v) { v.between?(1, 16_384) } }
# Fix #4: SELinux mode is now an explicit, configurable property that defaults to
# enforcing rather than silently disabling host security on every run.
property :selinux_mode,      String,  default: 'enforcing',
                             equal_to: %w(enforcing permissive disabled)
# Fix #3: Optional SHA-256 checksum for the downloaded KVM image archive.
# Strongly recommended — obtain the current value from the AWS documentation.
property :artifact_checksum, String

commercial_dl_location = 'https://dd958of58tzpr.cloudfront.net'
aws_dl_filename        = 'aws-storage-gateway-file-s3.kvm.zip'
target_directory       = '/opt/aws-sgw'

action :install do
  # Fix #4: Apply the caller-controlled SELinux mode instead of hard-coding permissive.
  selinux_state 'Set SELinux mode' do
    persistent true
    action new_resource.selinux_mode.to_sym
  end

  %w(
    qemu-kvm-core
    qemu-kvm-tools
    libvirt
    virt-manager
    virt-install
    virt-viewer
    virt-top
    libguestfs-tools
    libvirt-daemon-config-network
    unzip
  ).each do |pkg|
    package pkg do
      options '-y'
      action :install
    end
  end

  service 'libvirtd' do
    action [:enable, :start]
  end

  # Fix #7: Tighten directory modes — no world access, no unnecessary execute bit on
  # image/disk directories.  root owns the base dir with group-qemu read+exec.
  directory target_directory do
    owner 'root'
    group 'qemu'
    mode  '0750'
    action :create
  end

  directory "#{target_directory}/golden-images" do
    owner 'root'
    group 'root'
    mode  '0750'
    action :create
  end

  directory "#{target_directory}/sgw-disks" do
    owner 'qemu'
    group 'qemu'
    mode  '0750'
    action :create
  end

  # Fix #3: Wire in the optional checksum so Chef validates the download before use.
  # Fix #7: Mode 0640 — root rw, root-group r, world none.
  remote_file "#{target_directory}/commercial-#{aws_dl_filename}" do
    source          "#{commercial_dl_location}/#{aws_dl_filename}"
    owner           'root'
    group           'root'
    mode            '0640'
    checksum        new_resource.artifact_checksum if new_resource.artifact_checksum
    show_progress   true
    action          :create
    use_conditional_get true
    use_last_modified   true
  end

  # Fix #1: Array-form command — no shell is invoked, so metacharacters in any
  # interpolated value cannot escape the argument boundary.
  execute 'Extract AWS Commercial Template' do
    command ['unzip', '-o', "commercial-#{aws_dl_filename}", '-d', 'golden-images/']
    cwd     target_directory
    action  :run
    creates "#{target_directory}/golden-images/prod-us-east-1/prod-us-east-1.qcow2"
  end
end

action :create do
  # Fix #5: Replace exit(1) with a proper Chef exception so the run fails cleanly
  # with a meaningful message and full stack context.  Also removes the dead code
  # that followed the original exit() in the govcloud branch.
  case new_resource.aws_partition
  when 'govcloud'
    raise Chef::Exceptions::ValidationFailed,
          "GovCloud partition support is not yet implemented."
  when 'commercial'
    file_path = 'golden-images/prod-us-east-1/prod-us-east-1.qcow2'
  else
    raise Chef::Exceptions::ValidationFailed,
          "Unknown aws_partition '#{new_resource.aws_partition}'."
  end

  # Fix #1, #10: Replace the original `file` resource that read the entire binary
  # qcow2 into Ruby memory (and did so at compile time, before the not_if guard).
  # Use cp with a `creates` guard instead — safe, memory-efficient, idempotent.
  execute "Copy primary disk image - #{new_resource.name}" do
    command ['cp',
             "#{target_directory}/#{file_path}",
             "#{target_directory}/sgw-disks/#{new_resource.name}-primary-disk.qcow2"]
    action  :run
    creates "#{target_directory}/sgw-disks/#{new_resource.name}-primary-disk.qcow2"
  end

  # Fix #7: Mode 0660 for disk images — qemu rw, qemu-group rw, world none.
  # No execute bit needed on a disk image file.
  file "#{target_directory}/sgw-disks/#{new_resource.name}-primary-disk.qcow2" do
    owner  'qemu'
    group  'qemu'
    mode   '0660'
    action :create
  end

  # Fix #1: Array-form virt-install — shell metacharacters in new_resource.name
  # (or any other property) cannot inject additional commands.
  # Fix #2: shell_out replaces the race-prone /tmp file; virsh is queried inline
  # with an exact string match instead of an injectable regex.
  # Fix #8: --nographics replaces the unauthenticated, unencrypted VNC listener.
  # Serial and console options still provide full text-based console access.
  execute "Creating Storage Gateway - #{new_resource.name}" do
    user    'root'
    cwd     '/root'
    command [
      'virt-install',
      '--name',        new_resource.name,
      '--description', "#{new_resource.name} Storage Gateway VM",
      '--os-variant=rhel9-unknown',
      "--ram=#{new_resource.mem_allocation}",
      "--vcpus=#{new_resource.cpu_allocation}",
      '--disk', "path=#{target_directory}/sgw-disks/#{new_resource.name}-primary-disk.qcow2,bus=virtio,size=#{new_resource.primary_disk}",
      '--disk', "path=#{target_directory}/sgw-disks/#{new_resource.name}-cache-disk.qcow2,bus=virtio,size=#{new_resource.cache_disk}",
      '--network',     'default,model=virtio',
      '--serial',      'pty,target_type=isa-serial',
      '--console',     'pty,target_type=serial',
      '--nographics',
      '--autoconsole', 'none',
      '--import',
    ]
    only_if { !vm_exists? }
  end
end

action :delete do
  # Fix #1: Array-form virsh commands prevent name-based shell injection.
  # Fix #2: shell_out with exact string match replaces the world-readable /tmp file.
  execute "Power Down VM - #{new_resource.name}" do
    command ['virsh', 'destroy', new_resource.name]
    action  :run
    only_if { vm_exists? }
  end

  execute "Destroy VM - #{new_resource.name}" do
    command ['virsh', 'undefine', new_resource.name, '--remove-all-storage']
    action  :run
    only_if { vm_exists? }
  end
end

action_class do
  # Returns true if a VM with this resource's name is registered with libvirt.
  # Used by :create and :delete actions to guard idempotently without a temp file.
  def vm_exists?
    shell_out('virsh list --all --name').stdout.split("\n").map(&:strip).include?(new_resource.name)
  end
end
