#!/usr/bin/env bash
# ══════════════════════════════════════════════════════════════════════════════
# rebuild-module.sh — Recompila e recarrega o módulo de kernel linuwu_sense
# Execute com: sudo bash rebuild-module.sh [--no-reload]
#
# Use quando alterar o source vendorizado em linuwu-sense/ (ex.: adicionar um
# quirk DMI para um modelo novo). Atualiza a árvore DKMS a partir do source do
# repo, recompila, recarrega o módulo e valida que a interface predator_sense /
# nitro_sense apareceu no sysfs.
#
# Em Arch (pacman + makepkg), o source é instalado pelo pacote local
# packaging/linuwu-sense-dkms-local (provides/conflicts linuwu-sense-dkms-git):
# assim o pacman substitui o pacote AUR sem quebrar o arch-sense, e só UM
# linuwu_sense.ko (o com o quirk do PT316-51s) é compilado em updates/dkms/.
# Fora do Arch, cai no caminho antigo (cópia para /usr/src + dkms install).
#
# --no-reload: só instala/compila (usado pelo install.sh); não mexe no serviço
#              nem recarrega o módulo.
# ══════════════════════════════════════════════════════════════════════════════
set -e

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; NC='\033[0m'
info()    { echo -e "${GREEN}[✓]${NC} $*"; }
warn()    { echo -e "${YELLOW}[!]${NC} $*"; }
die()     { echo -e "${RED}[✗]${NC} $*"; exit 1; }

[[ $EUID -ne 0 ]] && die "Execute como root: sudo bash rebuild-module.sh"

RELOAD=1
[[ "${1:-}" == "--no-reload" ]] && RELOAD=0

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SRC="$SCRIPT_DIR/linuwu-sense"
MOD="linuwu_sense"

command -v dkms >/dev/null || die "dkms não instalado (sudo pacman -S dkms)."
[[ -f "$SRC/dkms.conf" ]] || die "Source vendorizado ausente em $SRC."

VER="$(sed -n 's/^PACKAGE_VERSION="\(.*\)"/\1/p' "$SRC/dkms.conf")"
[[ -n "$VER" ]] || VER="1.0"
DEST="/usr/src/${MOD}-${VER}"
ACER_DIR="/sys/module/${MOD}/drivers/platform:acer-wmi/acer-wmi"

PKGDIR="$SCRIPT_DIR/packaging/linuwu-sense-dkms-local"
PKGNAME="linuwu-sense-dkms-local"

# ── 1. Para o serviço ──────────────────────────────────────────────────────────
if (( RELOAD )); then
    info "Parando serviço..."
    systemctl stop linuwu-fan-control 2>/dev/null || true
fi

# ── 2. Instala o source e recompila via DKMS ───────────────────────────────────
if command -v pacman >/dev/null && command -v makepkg >/dev/null && [[ -f "$PKGDIR/PKGBUILD" ]]; then
    # makepkg se recusa a rodar como root → compila como o usuário que chamou o sudo
    BUILD_USER="${SUDO_USER:-}"
    [[ -n "$BUILD_USER" && "$BUILD_USER" != "root" ]] \
        || die "Rode via sudo a partir do seu usuário (makepkg não roda como root)."

    # Migração: /usr/src/<mod>-<ver> copiado por versões antigas deste script não
    # pertence a pacote nenhum — o pacman abortaria com "existe no sistema de arquivos".
    if [[ -e "$DEST" ]] && ! pacman -Qqo "$DEST" >/dev/null 2>&1; then
        info "Removendo cópia manual antiga de $DEST (agora vem do pacote)..."
        dkms remove -m "$MOD" -v "$VER" --all >/dev/null 2>&1 || true
        rm -rf "$DEST"
    fi

    info "Empacotando $PKGNAME a partir de linuwu-sense/..."
    sudo -u "$BUILD_USER" bash -c 'cd "$1" && makepkg -f --nodeps --noconfirm' _ "$PKGDIR" \
        || die "makepkg falhou em $PKGDIR"
    PKGFILE="$(ls -t "$PKGDIR"/$PKGNAME-*.pkg.tar.zst | head -1)"

    # --ask=4 (ALPM_QUESTION_CONFLICT_PKG): aceita remover o linuwu-sense-dkms-git
    # conflitante sem prompt. O hook 70-dkms-install compila para TODOS os kernels.
    info "Instalando $(basename "$PKGFILE") (substitui linuwu-sense-dkms-git, se presente)..."
    pacman -U --noconfirm --ask=4 "$PKGFILE" || die "pacman -U falhou."

    # O hook aborta ("already installed (unversioned module)") quando já existe um
    # linuwu_sense.ko que o DKMS não reconhece como deste módulo — p.ex. o que o
    # dkms remove do pacote AUR restaurou como "original". Força nesses kernels.
    for kdir in /lib/modules/*/; do
        k="$(basename "$kdir")"
        [[ -e "$kdir/build" ]] || continue   # sem headers → não dá para compilar
        dkms status -m "$MOD" -v "$VER" -k "$k" 2>/dev/null | grep -q ': installed' && continue
        if dkms install -m "$MOD" -v "$VER" -k "$k" --force >/dev/null 2>&1; then
            info "  instalado (--force) para $k"
        else
            warn "  falha para $k. Log: /var/lib/dkms/$MOD/$VER/build/make.log"
        fi
    done

    dkms status -m "$MOD" -v "$VER" -k "$(uname -r)" 2>/dev/null | grep -q ': installed' \
        || die "Módulo não ficou instalado para $(uname -r). Log: /var/lib/dkms/$MOD/$VER/build/make.log"
else
    info "Atualizando source do DKMS ($DEST)..."
    rm -rf "$DEST"
    cp -a "$SRC" "$DEST"

    # Compila para o kernel atual (obrigatório) E para todos os outros kernels
    # instalados que tenham headers (best-effort). Isso evita que as ventoinhas fiquem
    # em turbo após bootar num kernel para o qual o módulo nunca foi compilado — o DKMS
    # só rebuilda sozinho para kernels instalados DEPOIS do módulo ser registrado.
    RUNNING="$(uname -r)"
    info "Recompilando $MOD/$VER via DKMS para o kernel atual ($RUNNING)..."
    dkms remove -m "$MOD" -v "$VER" --all >/dev/null 2>&1 || true
    dkms add -m "$MOD" -v "$VER" >/dev/null 2>&1 || true
    if ! dkms install -m "$MOD" -v "$VER" -k "$RUNNING" --force; then
        die "Falha ao compilar para $RUNNING. Log: /var/lib/dkms/$MOD/$VER/$RUNNING/build/make.log"
    fi

    for kdir in /lib/modules/*/; do
        k="$(basename "$kdir")"
        [[ "$k" == "$RUNNING" ]] && continue
        [[ -e "$kdir/build" ]] || continue   # sem headers → não dá para compilar
        if dkms install -m "$MOD" -v "$VER" -k "$k" --force >/dev/null 2>&1; then
            info "  também compilado para $k"
        else
            warn "  pulado $k (sem headers ou falha de build)"
        fi
    done
fi
depmod -a

if (( ! RELOAD )); then
    info "Módulo instalado (--no-reload: serviço e módulo carregado não foram tocados)."
    exit 0
fi

# ── 3. Recarrega o módulo ──────────────────────────────────────────────────────
info "Recarregando o módulo..."
modprobe -r "$MOD" 2>/dev/null || true
modprobe "$MOD"

# O platform_profile (quiet/balanced/performance) some enquanto o módulo está
# descarregado; o power-profiles-daemon pode ficar preso no estado de antes e
# recusar "performance". Reinicia para ele redetectar o platform_profile.
systemctl try-restart power-profiles-daemon 2>/dev/null || true

# ── 4. Valida que a interface apareceu no sysfs ────────────────────────────────
if [[ -e "$ACER_DIR/predator_sense/fan_speed" ]]; then
    info "Interface predator_sense ativa. fan_speed = $(cat "$ACER_DIR/predator_sense/fan_speed" 2>/dev/null)"
elif [[ -e "$ACER_DIR/nitro_sense/fan_speed" ]]; then
    info "Interface nitro_sense ativa. fan_speed = $(cat "$ACER_DIR/nitro_sense/fan_speed" 2>/dev/null)"
else
    warn "Módulo carregado, mas nenhuma interface predator_sense/nitro_sense apareceu."
    warn "Modelo provavelmente não reconhecido pelo DMI. Confira:"
    warn "  cat /sys/class/dmi/id/product_name   (e adicione um quirk em linuwu-sense/src/linuwu_sense.c)"
    die "Interface de controle de fan não disponível."
fi

# ── 5. Religa o serviço ────────────────────────────────────────────────────────
info "Religando o serviço..."
systemctl start linuwu-fan-control 2>/dev/null || true
info "Serviço: $(systemctl is-active linuwu-fan-control 2>/dev/null)"
info "Concluído."
