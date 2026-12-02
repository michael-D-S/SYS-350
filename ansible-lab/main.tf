# main.tf: SYS-350 Module 11 Enrichment, Ansible and Windows (msargent)
# Built from ~/enterprise-build/main.tf (the Module 5 fixed instructor file),
# as the lab doc says. The lab folder's reference main.tf was not provided,
# so Phases 2-4 here are rebuilt for this lab; Phase 6 is the lab's block.
#
# DEVIATIONS from the lab doc (shared host cncs206):
#   - No libvirt "default" network exists on cncs206 (atolbert owns virbr0
#     and virbr1), so Terraform creates its own NAT network msargent-ad on
#     the lab's subnet 192.168.122.0/24. Addresses .20/.21 are unchanged.
#   - Disks live in the msargent-default pool (/var/lib/libvirt/images/msargent)
#     as thin qcow2 overlays on the golden images, not full copies.
#   - Host ports 3006-3009 instead of 3002-3005 (dockur lab still deployed).
#   - Linux targets and router belong to the companion lab; their inputs
#     default to empty so the Phase 6 block works unchanged.

# ===================================================================
# Phase 1: providers
# ===================================================================
terraform {
  required_providers {
    docker = {
      source  = "kreuzwerker/docker"
      version = "~> 3.0"
    }
    libvirt = {
      source  = "dmacvicar/libvirt"
      version = "~> 0.9"
    }
    local = {
      source  = "hashicorp/local"
      version = "~> 2.5"
    }
  }
}

provider "docker" {}

provider "libvirt" {
  uri = "qemu:///system"
}

variable "student_name" {
  type = string
  validation {
    condition     = can(regex("^[a-z]{2,10}$", var.student_name))
    error_message = "Student name must be 2-10 lowercase letters."
  }
}

variable "windows_network" {
  description = "Name suffix of the libvirt NAT network the Windows VMs share"
  type        = string
  default     = "ad"
}

variable "windows_subnet" {
  description = "Subnet of the Windows NAT network"
  type        = string
  default     = "192.168.122.0/24"
}

variable "network_subnets" {
  description = "Segment subnets (companion Linux lab); written to the inventory"
  type        = map(string)
  default     = {}
}

variable "vms" {
  description = "Windows VMs. Key suffix after the last dash is the profile."
  type = map(object({
    os          = string
    ip          = string
    rdp_port    = number
    viewer_port = number
    memory_mb   = optional(number)
    vcpu        = optional(number)
  }))
  default = {}

  validation {
    condition     = alltrue([for v in values(var.vms) : contains(["win2025core", "win11"], v.os)])
    error_message = "os must be win2025core or win11."
  }
}

# Companion Linux lab inputs. Empty here so Phase 6 renders cleanly.
variable "linux_hosts" {
  type    = map(object({ login_port = number }))
  default = {}
}

variable "router" {
  type    = object({ login_port = number })
  default = null
}

# ===================================================================
# Phase 2: locals (per-OS defaults folded into the vms input)
# ===================================================================
locals {
  os_defaults = {
    # win2k25.qcow2 is MBR (dos): BIOS boot, no UEFI.
    win2025core = {
      image      = "/opt/images/win2k25.qcow2"
      vcpu       = 2
      memory_mb  = 2048
      uefi       = false
      loader     = null
      nvram_tmpl = null
    }
    # win11.qcow2 is GPT: UEFI with the Microsoft-keys OVMF build.
    win11 = {
      image      = "/opt/images/win11.qcow2"
      vcpu       = 4
      memory_mb  = 4096
      uefi       = true
      loader     = "/usr/share/OVMF/OVMF_CODE_4M.ms.fd"
      nvram_tmpl = "/usr/share/OVMF/OVMF_VARS_4M.ms.fd"
    }
  }

  pool_name = "${var.student_name}-default"
  pool_path = "/var/lib/libvirt/images/${var.student_name}"
  net_name  = "${var.student_name}-${var.windows_network}"

  windows = { for name, cfg in var.vms : name => {
    os          = cfg.os
    ip          = cfg.ip
    rdp_port    = cfg.rdp_port
    viewer_port = cfg.viewer_port
    image       = local.os_defaults[cfg.os].image
    memory      = coalesce(cfg.memory_mb, local.os_defaults[cfg.os].memory_mb) * 1024
    vcpu        = coalesce(cfg.vcpu, local.os_defaults[cfg.os].vcpu)
    uefi        = local.os_defaults[cfg.os].uefi
    loader      = local.os_defaults[cfg.os].loader
    nvram_tmpl  = local.os_defaults[cfg.os].nvram_tmpl
    # Fixed MAC so the DHCP reservation always hands back the same IP.
    mac  = format("52:54:00:ad:00:%02x", tonumber(split(".", cfg.ip)[3]))
    disk = "/var/lib/libvirt/images/${var.student_name}/${name}.qcow2"
  } }

  dc_key     = try([for k, v in local.windows : k if v.os == "win2025core"][0], "")
  client_key = try([for k, v in local.windows : k if v.os == "win11"][0], "")
  dc_ip      = local.dc_key != "" ? local.windows[local.dc_key].ip : ""
  ad_subnet  = var.windows_subnet

  seg_subnets = var.network_subnets
  router_ips  = {}
}

# ===================================================================
# Phase 3: the shared Windows segment (NAT + DHCP reservations)
# ===================================================================
resource "libvirt_network" "ad" {
  name      = local.net_name
  autostart = true

  forward = {
    mode = "nat"
  }

  ips = [{
    address = cidrhost(var.windows_subnet, 1)
    prefix  = tonumber(split("/", var.windows_subnet)[1])
    family  = "ipv4"
    dhcp = {
      ranges = [{
        start = cidrhost(var.windows_subnet, 100)
        end   = cidrhost(var.windows_subnet, 254)
      }]
      hosts = [for k, v in local.windows : {
        mac  = v.mac
        name = k
        ip   = v.ip
      }]
    }
  }]
}

# ===================================================================
# Phase 4: Windows disks, domains, and host-side RDP forwards
# ===================================================================

# Thin overlay on the golden image. The golden file is only read.
resource "terraform_data" "windows_disk" {
  for_each = local.windows

  input = {
    disk = each.value.disk
  }

  provisioner "local-exec" {
    command = "sudo qemu-img create -f qcow2 -F qcow2 -b ${each.value.image} ${each.value.disk}"
  }

  provisioner "local-exec" {
    when    = destroy
    command = "sudo rm -f ${self.input.disk}"
  }
}

resource "libvirt_domain" "windows" {
  for_each = local.windows

  name        = each.key
  memory      = each.value.memory
  memory_unit = "KiB"
  vcpu        = each.value.vcpu
  type        = "kvm"
  autostart   = true
  running     = true

  # Module 5 FIX 1: host-passthrough, or the guest loops in Automatic Repair.
  cpu = {
    mode = "host-passthrough"
  }

  clock = {
    offset = "localtime"
    timer  = [{ name = "hypervclock", present = "yes" }]
  }

  features = {
    acpi = true
    apic = {}
    smm  = each.value.uefi ? { state = "on" } : null
    hyper_v = {
      mode        = "custom"
      relaxed     = { state = "on" }
      vapic       = { state = "on" }
      spinlocks   = { state = "on", retries = 4095 }
      vp_index    = { state = "on" }
      runtime     = { state = "on" }
      synic       = { state = "on" }
      stimer      = { state = "on", direct = { state = "on" } }
      frequencies = { state = "on" }
      tlb_flush   = { state = "on", direct = { state = "on" } }
      ipi         = { state = "on" }
      evmcs       = { state = "on" }
    }
  }

  os = {
    type         = "hvm"
    type_arch    = "x86_64"
    type_machine = "q35"
    # Module 5 FIX 2: UEFI only for win11; the Server image is BIOS/MBR.
    firmware        = each.value.uefi ? "efi" : null
    loader          = each.value.uefi ? each.value.loader : null
    loader_readonly = each.value.uefi ? "yes" : null
    loader_type     = each.value.uefi ? "pflash" : null
    loader_format   = each.value.uefi ? "raw" : null
    nv_ram = each.value.uefi ? {
      nv_ram          = "/var/lib/libvirt/qemu/nvram/${each.key}_VARS.fd"
      template        = each.value.nvram_tmpl
      template_format = "raw"
      format          = "raw"
    } : null
    boot_devices = [{ dev = "hd" }]
  }

  devices = {
    disks = [{
      source = {
        file = {
          file = each.value.disk
        }
      }
      driver = { type = "qcow2" }
      target = {
        dev = "sda"
        bus = "sata"
      }
    }]

    interfaces = [{
      model = { type = "e1000e" }
      mac   = { address = each.value.mac }
      source = {
        network = { network = libvirt_network.ad.name }
      }
    }]

    # SPICE console on the viewer_port, loopback only (reach it via SSH tunnel).
    graphics = [{
      spice = {
        auto_port = false
        port      = each.value.viewer_port
        listen    = "127.0.0.1"
      }
    }]

    tpms = [{
      model = "tpm-crb"
      backend = {
        emulator = {
          version = "2.0"
        }
      }
    }]

    serials = [{ type = "pty" }]
    consoles = [{
      type   = "pty"
      target = { type = "serial", port = 0 }
    }]
  }

  depends_on = [terraform_data.windows_disk]
}

# RDP forward: host 127.0.0.1:rdp_port -> guest ip:3389. Host networking
# so the forwarder reaches the NAT segment the same way the host does.
resource "docker_image" "socat" {
  name = "alpine/socat:latest"
}

resource "docker_container" "rdp_forward" {
  for_each = local.windows

  name         = "${each.key}-rdp-fwd"
  image        = docker_image.socat.image_id
  network_mode = "host"
  restart      = "unless-stopped"
  command = [
    "TCP-LISTEN:${each.value.rdp_port},fork,reuseaddr,bind=127.0.0.1",
    "TCP:${each.value.ip}:3389",
  ]
}

# ===================================================================
# Phase 5: outputs
# ===================================================================
output "windows_vms" {
  value = { for k, v in local.windows : k => "${v.os} | ${v.ip} | rdp 127.0.0.1:${v.rdp_port} | spice 127.0.0.1:${v.viewer_port}" }
}

output "windows_network" {
  value = "${libvirt_network.ad.name} (${var.windows_subnet})"
}

# ===================================================================
# Phase 6: the Ansible handoff (from the lab doc, unchanged)
# ===================================================================
# Terraform knows the IPs, ports and subnets, so it writes the inventory.
# ansible/ holds the playbooks and group_vars; inventory.ini is generated and
# gitignored.
locals {
  # Built line by line so no indentation sneaks into the INI file. The router
  # host is "gw" because a host and a group cannot share the name "router".
  # Windows hosts carry no port: their login is WinRM (group_vars/windows.yml).
  inventory_content = join("\n", concat(
    [
      "# Generated by terraform apply. Do not edit; change main.tf and re-run.",
      "[dc]",
      local.dc_key != "" ? "dc ansible_host=${local.windows[local.dc_key].ip}" : "",
      "",
      "[windows_clients]",
      local.client_key != "" ? "client ansible_host=${local.windows[local.client_key].ip}" : "",
      "",
      "[linux_targets]",
    ],
    [for k, v in var.linux_hosts : "${k} ansible_host=127.0.0.1 ansible_port=${v.login_port}"],
    [
      "",
      "[router]",
      var.router != null ? "gw ansible_host=127.0.0.1 ansible_port=${var.router.login_port}" : "",
      "",
      "[windows:children]",
      "dc",
      "windows_clients",
      "",
      "[linux:children]",
      "linux_targets",
      "router",
      "",
      "[all:vars]",
      "ad_domain=${var.student_name}.local",
      "student_name=${var.student_name}",
      "dc_ip=${local.dc_ip}",
      "ad_subnet=${local.ad_subnet}",
    ],
    [for s, sn in local.seg_subnets : "${s}_subnet=${sn}"],
    [for s, ip in local.router_ips : "router_${s}_ip=${ip}"],
  ))
}

resource "local_file" "inventory" {
  filename = "${path.module}/ansible/inventory.ini"
  content  = local.inventory_content
}
