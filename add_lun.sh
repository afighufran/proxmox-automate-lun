#!/bin/bash

# Pastikan script dijalankan sebagai root
if [ "$EUID" -ne 0 ]; then
  echo "Tolong jalankan script ini sebagai root."
  exit 1
fi

# Meminta input nama untuk storage/alias
echo -n "Masukkan nama untuk LUN/Storage baru (misal: DB-JKT-02): "
read ALIAS_NAME

if [ -z "$ALIAS_NAME" ]; then
  echo "Error: Nama tidak boleh kosong!"
  exit 1
fi

if [[ ! "$ALIAS_NAME" =~ ^[a-zA-Z0-9_-]+$ ]]; then
  echo "Error: Nama '$ALIAS_NAME' tidak valid! Tanpa spasi!"
  exit 1
fi

VG_NAME="$ALIAS_NAME"
PVE_STORAGE="$ALIAS_NAME"

echo "[1/7] Melakukan soft rescan SCSI (berjaga-jaga jika belum di-scan manual)..."
for host in /sys/class/scsi_host/host*/scan; do
    if [ -f "$host" ]; then
        echo "- - -" > "$host"
    fi
done
sleep 3

echo "[2/7] Menganalisa State WWID Hardware vs Konfigurasi..."

# A. Ambil WWID yang SUDAH TERDAFTAR di multipath.conf
CONFIGURED_WWIDS=""
if [ -f /etc/multipath.conf ]; then
    CONFIGURED_WWIDS=$(grep -i 'wwid' /etc/multipath.conf | grep -Eo '[0-9a-fA-F]{32,40}' | sort -u)
fi

# B. Ambil WWID AKTIF dari semua disk di Linux (Filter by Mountpoint)
SYSTEM_WWIDS=$(for dev in /dev/sd*; do
    # 1. Hanya proses base disk (sda, sdb), abaikan partisi langsung (sda1, sdb2)
    if [[ "$dev" =~ [0-9]$ ]]; then continue; fi

    # 2. Cek apakah disk atau sub-volumenya (LVM/Partisi) memiliki mountpoint
    # Jika hasil lsblk mengembalikan karakter apa pun (tidak kosong), berarti disk sedang dipakai OS/Data
    if lsblk -n -o MOUNTPOINT "$dev" 2>/dev/null | grep -q '[^[:space:]]'; then
        continue
    fi
    
    # 3. Ambil WWID langsung dari kernel block device
    /lib/udev/scsi_id -g -u -d "$dev" 2>/dev/null
done | grep -Eo '[0-9a-fA-F]{32,40}' | sort -u)

echo "[3/7] Mencari LUN yang belum dikonfigurasi (Unmapped LUNs)..."

# C. Logika Perbandingan: Hardware yang ADA, tapi BELUM ADA di Config
NEW_LUN_WWID=$(comm -13 <(echo "$CONFIGURED_WWIDS") <(echo "$SYSTEM_WWIDS"))
WWID_COUNT=$(echo "$NEW_LUN_WWID" | sed '/^\s*$/d' | wc -l)

if [ -z "$NEW_LUN_WWID" ]; then
    echo "Error: Semua LUN yang terdeteksi sudah terdaftar di multipath.conf atau memiliki mountpoint. Tidak ada LUN baru."
    exit 1
elif [ "$WWID_COUNT" -gt 1 ]; then
    echo "Error: Terdeteksi ada $WWID_COUNT LUN menggantung (belum dikonfigurasi). Script dibatalkan agar tidak salah format."
    echo "Daftar WWID yang menggantung:"
    echo "$NEW_LUN_WWID"
    exit 1
fi

echo ">> Ditemukan 1 LUN Unmapped dengan WWID: $NEW_LUN_WWID"

echo "[4/7] Mendaftarkan WWID ke whitelist & /etc/multipath.conf..."
multipath -a "$NEW_LUN_WWID" > /dev/null 2>&1

if ! grep -q "multipaths {" /etc/multipath.conf; then
    echo -e "\nmultipaths {\n}" >> /etc/multipath.conf
fi

sed -i "/multipaths {/a \ \ \ \ multipath {\n\ \ \ \ \ \ \ \ wwid \"$NEW_LUN_WWID\"\n\ \ \ \ \ \ \ \ alias \"$ALIAS_NAME\"\n\ \ \ \ }" /etc/multipath.conf

echo "[5/7] Merakit jalur (Reload multipathd)..."
systemctl restart multipathd
sleep 3
multipath -r > /dev/null 2>&1
sleep 3

MPATH_DEV="/dev/mapper/$ALIAS_NAME"

if [ ! -b "$MPATH_DEV" ]; then
    echo "Error: Device $MPATH_DEV gagal terbentuk di /dev/mapper/."
    exit 1
fi

echo "[6/7] Mengecek Physical Volume (PV) & Volume Group (VG)..."
if ! pvs | grep -q "$ALIAS_NAME"; then
    pvcreate "$MPATH_DEV"
else
    echo ">> PV sudah ada, melewati pembuatan PV..."
fi

if ! vgs | grep -q "$VG_NAME"; then
    vgcreate "$VG_NAME" "$MPATH_DEV"
else
    echo ">> VG sudah ada, melewati pembuatan VG..."
fi

echo "[7/7] Mengecek Pendaftaran Proxmox Datacenter Storage..."
if ! pvesm status | grep -q "^$PVE_STORAGE"; then
    pvesm add lvm "$PVE_STORAGE" --vgname "$VG_NAME" --content rootdir,images --shared 1 --snapshot-as-volume-chain 1 --saferemove 1
else
    echo ">> Storage sudah terdaftar di PVE Datacenter, melewati penambahan..."
fi

echo "======================================================="
echo "SUKSES! LUN baru siap digunakan."
echo "Alias Device : $MPATH_DEV"
echo "WWID LUN     : $NEW_LUN_WWID"
echo "Volume Group : $VG_NAME"
echo "======================================================="