#!/bin/bash
# =====================================================================
# build-x86-ova.sh — build the Uploadry target as an x86_64 VM and
# export it as an OVA, uploadable to VulnHub / TryHackMe / HTB review.
#
# Runs on Apple Silicon using QEMU TCG (x86 emulation — slow but works).
# Reuses provision/provision.sh unchanged via cloud-init.
#
#   ./build/build-x86-ova.sh
#
# Output: dist/uploadry.ova
# =====================================================================
set -euo pipefail

REPO="$(cd "$(dirname "$0")/.." && pwd)"
ART="${ART_DIR:-${TMPDIR:-/tmp}/uploadry-build/ova}"
DIST="$REPO/dist"
IMG_URL="https://cloud-images.ubuntu.com/releases/22.04/release/ubuntu-22.04-server-cloudimg-amd64.img"
DISK_GB=10
NAME=uploadry

mkdir -p "$ART" "$DIST"
cd "$ART"

echo "[*] 1/7 Fetching Ubuntu 22.04 amd64 cloud image ..."
[ -f base.img ] || curl -fL --retry 3 -o base.img "$IMG_URL"
cp -f base.img disk.qcow2
qemu-img resize disk.qcow2 "${DISK_GB}G"

echo "[*] 2/7 Packing the lab payload ..."
tar czf lab.tgz -C "$REPO" webapp provision
base64 < lab.tgz | sed 's/^/      /' > lab.b64   # 6-space indent for YAML (BSD base64: read stdin)

echo "[*] 3/7 Writing cloud-init seed ..."
cat > meta-data <<EOF
instance-id: ${NAME}-build
local-hostname: ${NAME}
EOF

cat > build-inside.sh <<'INSIDE'
#!/bin/bash
mkdir -p /opt/lab
tar xzf /root/lab.tgz -C /opt/lab
{
  if USER_FLAG="__USER_FLAG__" ROOT_FLAG="__ROOT_FLAG__" ROOT_PASS="__ROOT_PASS__" bash /opt/lab/provision/provision.sh; then
    # provision.sh already writes /home/michael/user.txt and /root/root.txt

    # --- Legacy BIOS only (TryHackMe/AWS) ---------------------------------
    # The Ubuntu cloud image is hybrid BIOS+UEFI (it carries an EFI System
    # Partition). AWS import sees the ESP and launches the AMI as UEFI, and at
    # THM's default 512 MB UEFI dies in GRUB with "EFI stub: ERROR: Failed to
    # allocate usable memory for kernel" (THM support, 4 uploads, same error).
    # So strip every UEFI path: drop the ESP mount, the EFI GRUB/shim packages
    # and the ESP partition itself, and (re)install GRUB for i386-pc BIOS.
    export DEBIAN_FRONTEND=noninteractive
    umount /boot/efi 2>/dev/null || true
    sed -i '\#[[:space:]]/boot/efi[[:space:]]#d' /etc/fstab
    apt-get purge -y --allow-remove-essential grub-efi-amd64-signed grub-efi-amd64-bin shim-signed mokutil efibootmgr || echo "LAB-BUILD-FAIL efi-purge"
    echo "grub-pc grub-pc/install_devices multiselect /dev/vda" | debconf-set-selections
    grub-install --target=i386-pc /dev/vda || echo "LAB-BUILD-FAIL grub-install"
    update-grub
    ESP=$(sfdisk -l /dev/vda | awk '/EFI System/ {print $1}' | head -1)
    [ -n "$ESP" ] && sfdisk --no-reread --force --delete /dev/vda "${ESP##*[a-z]}"
    sfdisk -l /dev/vda

    # --- Network: THM's recommended netplan --------------------------------
    # Their NIC is ens5. One static netplan: match en* (eth* too, for Xen
    # types), DHCPv4, no MAC and no static IP. cloud-init must not write its
    # own MAC-pinned 50-cloud-init.yaml on top, so its network config is off.
    printf 'network: {config: disabled}\n' > /etc/cloud/cloud.cfg.d/99-disable-network-config.cfg
    rm -f /etc/netplan/*.yaml
    cat > /etc/netplan/01-lab-dhcp.yaml <<'NET'
network:
  version: 2
  ethernets:
    lab-en:
      match:
        name: "en*"
      dhcp4: true
    lab-eth:
      match:
        name: "eth*"
      dhcp4: true
NET
    chmod 600 /etc/netplan/01-lab-dhcp.yaml

    # --- Services enabled at boot + UFW ------------------------------------
    systemctl enable ssh apache2 lab-netfallback.service
    ufw allow 22/tcp || true; ufw allow 80/tcp || true
    echo "lab-check: ssh=$(systemctl is-enabled ssh) apache2=$(systemctl is-enabled apache2) ufw=$(ufw status | head -1)"

    # clean cloud-init so the image boots fresh on the target platform
    cloud-init clean --logs || true
    # Unique identity per deployed instance (one AMI -> many VMs): empty the
    # machine-id so systemd regenerates it on first boot, avoiding a shared DHCP
    # DUID / identity across every deployed copy. Drop any legacy persistent-net
    # udev rule too, so the NIC is never pinned to a build-time name on AWS.
    : > /etc/machine-id; rm -f /var/lib/dbus/machine-id /etc/udev/rules.d/70-persistent-net.rules 2>/dev/null || true
    rm -f /root/lab.tgz /root/build-inside.sh
    echo "LAB-BUILD-OK"
  else
    echo "LAB-BUILD-FAIL rc=$?"
  fi
} > /dev/console 2>&1
sync
poweroff
INSIDE

# Bake the real flags (from the host env) into the in-VM build script, or leave
# them empty so the provisioner uses its redacted placeholders.
sed -i '' "s|__USER_FLAG__|${USER_FLAG:-}|; s|__ROOT_FLAG__|${ROOT_FLAG:-}|; s|__ROOT_PASS__|${ROOT_PASS:-}|" build-inside.sh

{
  echo "#cloud-config"
  echo "write_files:"
  echo "  - path: /root/lab.tgz"
  echo "    encoding: b64"
  echo "    content: |"
  cat lab.b64
  echo "  - path: /root/build-inside.sh"
  echo "    permissions: '0755'"
  echo "    content: |"
  sed 's/^/      /' build-inside.sh
  echo "runcmd:"
  echo "  - [ bash, /root/build-inside.sh ]"
} > user-data

# Build the seed ISO from a dir holding ONLY the two cloud-init files,
# so the image stays tiny (never include the multi-GB disks).
rm -rf seeddir && mkdir seeddir && cp user-data meta-data seeddir/
rm -f seed.iso
hdiutil makehybrid -quiet -iso -joliet -default-volume-name CIDATA -o seed.iso seeddir

echo "[*] 4/7 Booting emulated x86 VM to provision (this is slow under TCG) ..."
rm -f serial.log
qemu-system-x86_64 \
  -machine q35 -accel tcg -cpu max -m 2048 -smp 2 \
  -drive file=disk.qcow2,if=virtio,format=qcow2 \
  -drive file=seed.iso,if=virtio,format=raw,readonly=on \
  -netdev user,id=n0 -device virtio-net-pci,netdev=n0 \
  -display none -serial file:serial.log -no-reboot 2> qemu.err || true

echo "[*] 5/7 Checking provisioning result ..."
if grep -q "LAB-BUILD-OK" serial.log && ! grep -q "LAB-BUILD-FAIL" serial.log; then
  echo "    provisioning OK"
else
  echo "!!! provisioning did NOT report success. Tail of serial log:"
  tail -40 serial.log || true
  exit 1
fi

echo "[*] 6/7 Converting disk to stream-optimized VMDK ..."
qemu-img convert -O vmdk -o subformat=streamOptimized disk.qcow2 "${NAME}-disk.vmdk"
VMDK="${NAME}-disk.vmdk"
VMDK_SIZE=$(stat -f%z "$VMDK")
CAP=$(( DISK_GB * 1024 * 1024 * 1024 ))

echo "[*] 7/7 Writing OVF and packaging OVA ..."
cat > "${NAME}.ovf" <<OVF
<?xml version="1.0" encoding="UTF-8"?>
<Envelope xmlns="http://schemas.dmtf.org/ovf/envelope/1" xmlns:ovf="http://schemas.dmtf.org/ovf/envelope/1" xmlns:rasd="http://schemas.dmtf.org/wbem/wscim/1/cim-schema/2/CIM_ResourceAllocationSettingData" xmlns:vssd="http://schemas.dmtf.org/wbem/wscim/1/cim-schema/2/CIM_VirtualSystemSettingData" xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance" xmlns:vmw="http://www.vmware.com/schema/ovf">
  <References>
    <File ovf:href="${VMDK}" ovf:id="file1" ovf:size="${VMDK_SIZE}"/>
  </References>
  <DiskSection>
    <Info>Virtual disk information</Info>
    <Disk ovf:capacity="${CAP}" ovf:diskId="vmdisk1" ovf:fileRef="file1" ovf:format="http://www.vmware.com/interfaces/specifications/vmdk.html#streamOptimized"/>
  </DiskSection>
  <NetworkSection>
    <Info>The list of logical networks</Info>
    <Network ovf:name="NAT">
      <Description>NAT network</Description>
    </Network>
  </NetworkSection>
  <VirtualSystem ovf:id="${NAME}">
    <Info>Uploadry - deliberately vulnerable lab target</Info>
    <Name>${NAME}</Name>
    <OperatingSystemSection ovf:id="94" ovf:version="22.04">
      <Info>Ubuntu 22.04 (64-bit)</Info>
      <Description>Ubuntu_64</Description>
    </OperatingSystemSection>
    <VirtualHardwareSection>
      <Info>Virtual hardware requirements</Info>
      <System>
        <vssd:ElementName>Virtual Hardware Family</vssd:ElementName>
        <vssd:InstanceID>0</vssd:InstanceID>
        <vssd:VirtualSystemType>virtualbox-2.2</vssd:VirtualSystemType>
      </System>
      <!-- Legacy BIOS, never EFI: the disk has no EFI System Partition. -->
      <vmw:Config ovf:required="false" vmw:key="firmware" vmw:value="bios"/>
      <Item>
        <rasd:Caption>1 virtual CPU</rasd:Caption>
        <rasd:Description>Number of virtual CPUs</rasd:Description>
        <rasd:ElementName>1 virtual CPU</rasd:ElementName>
        <rasd:InstanceID>1</rasd:InstanceID>
        <rasd:ResourceType>3</rasd:ResourceType>
        <rasd:VirtualQuantity>1</rasd:VirtualQuantity>
      </Item>
      <Item>
        <rasd:AllocationUnits>MegaBytes</rasd:AllocationUnits>
        <rasd:Caption>512 MB of memory</rasd:Caption>
        <rasd:Description>Memory Size</rasd:Description>
        <rasd:ElementName>512 MB of memory</rasd:ElementName>
        <rasd:InstanceID>2</rasd:InstanceID>
        <rasd:ResourceType>4</rasd:ResourceType>
        <rasd:VirtualQuantity>512</rasd:VirtualQuantity>
      </Item>
      <Item>
        <rasd:Address>0</rasd:Address>
        <rasd:Caption>sataController0</rasd:Caption>
        <rasd:Description>SATA Controller</rasd:Description>
        <rasd:ElementName>sataController0</rasd:ElementName>
        <rasd:InstanceID>3</rasd:InstanceID>
        <rasd:ResourceSubType>AHCI</rasd:ResourceSubType>
        <rasd:ResourceType>20</rasd:ResourceType>
      </Item>
      <Item>
        <rasd:AddressOnParent>0</rasd:AddressOnParent>
        <rasd:Caption>disk1</rasd:Caption>
        <rasd:Description>Disk Image</rasd:Description>
        <rasd:ElementName>disk1</rasd:ElementName>
        <rasd:HostResource>ovf:/disk/vmdisk1</rasd:HostResource>
        <rasd:InstanceID>4</rasd:InstanceID>
        <rasd:Parent>3</rasd:Parent>
        <rasd:ResourceType>17</rasd:ResourceType>
      </Item>
      <Item>
        <rasd:AutomaticAllocation>true</rasd:AutomaticAllocation>
        <rasd:Caption>Ethernet adapter on 'NAT'</rasd:Caption>
        <rasd:Connection>NAT</rasd:Connection>
        <rasd:ElementName>Ethernet adapter on 'NAT'</rasd:ElementName>
        <rasd:InstanceID>5</rasd:InstanceID>
        <rasd:ResourceSubType>E1000</rasd:ResourceSubType>
        <rasd:ResourceType>10</rasd:ResourceType>
      </Item>
    </VirtualHardwareSection>
  </VirtualSystem>
</Envelope>
OVF

rm -f "$DIST/${NAME}.ova"
COPYFILE_DISABLE=1 tar -cf "$DIST/${NAME}.ova" -C "$ART" "${NAME}.ovf" "${VMDK}"

echo "[+] Done: $DIST/${NAME}.ova"
ls -lh "$DIST/${NAME}.ova"
