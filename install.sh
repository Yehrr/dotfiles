#!/usr/bin/env bash
# ============================================================================ #
#                        install.sh - full setup script                        #
#   - packages (repo + AUR, base + optional desktop)                           #
#   - dotfiles via GNU stow (~) and /etc files                                 #
#   - SDDM / GRUB themes, locale, makepkg, shell, services                     #
# ============================================================================ #

set -uo pipefail

SRC="$(cd "$(dirname "$0")" && pwd)"
LOG_FILE="$SRC/install.log"
BACKUP_DIR="$HOME/.dotfiles-backup/$(date +%Y%m%d-%H%M%S)"
MACHINE=""            # "desktop" or "laptop"

# ---------------------------------------------------------------------------- #
#                                  HELPERS                                     #
# ---------------------------------------------------------------------------- #
_info()    { printf '\033[32m[INFO]\033[0m %s\n' "$*"; }
_warning() { printf '\033[33m[WARNING]\033[0m %s\n' "$*"; }
_error()   { printf '\033[31m[ERROR]\033[0m %s\n' "$*"; }
_step()    { printf '\n\033[1;36m==> %s\033[0m\n' "$*"; }
die()      { _error "$*"; exit 1; }
has()      { command -v "$1" >/dev/null 2>&1; }

# yes/no question, default yes; success = yes
confirm() {
    local answer
    read -r -p "$1"$'\033[32m [Y/n] \033[0m' answer
    [[ ! "$answer" =~ ^[nN] ]]
}

# list the packages of $1 (comments and blank lines ignored) that are missing
missing_packages() {
    [[ -f "$1" ]] || return 0
    local pkgs
    pkgs=$(sed 's/#.*//' "$1" | xargs)
    [[ -n "$pkgs" ]] && pacman -T $pkgs | xargs
}

# install the missing packages of list $1 with command $2... (after a prompt)
install_list() {
    local list="$1"; shift
    local missing
    missing=$(missing_packages "$SRC/$list")
    if [[ -z "$missing" ]]; then
        _info "$list: everything already installed"
        return
    fi
    _warning "$list: missing packages: $missing"
    if confirm "Install these packages?"; then
        "$@" -S --needed --noconfirm $missing || _error "$list: installation failed"
    else
        _warning "Skipped (if you know what you're doing)"
    fi
}

# enable a systemd unit if it exists; $1 = "system" or "user"
enable_unit() {
    local scope="$1" unit="$2" ctl=(sudo systemctl)
    [[ "$scope" == user ]] && ctl=(systemctl --user)
    if "${ctl[@]}" cat "$unit" >/dev/null 2>&1; then
        "${ctl[@]}" enable --now "$unit" >> "$LOG_FILE" 2>&1 \
            && _info "$unit enabled ($scope)" || _error "failed to enable $unit"
    else
        _warning "$unit not found, skipping"
    fi
}

# set KEY=VALUE in a root-owned config file (replace the line or append it)
set_conf() {
    local file="$1" key="$2" value="$3"
    if grep -q "^$key=" "$file"; then
        sudo sed -i "s|^$key=.*|$key=$value|" "$file"
    else
        echo "$key=$value" | sudo tee -a "$file" >/dev/null
    fi
    _info "$key=$value set in $file"
}

# ---------------------------------------------------------------------------- #
#                                 PREREQUISITES                                #
# ---------------------------------------------------------------------------- #
preflight() {
    _step "Pre-flight checks"

    # makepkg (yay) refuses to run as root
    if [[ $EUID -eq 0 ]]; then
        _error "This script must NOT be run as root (makepkg refuses to run as root)."
        cat <<'EOF'
    Create a user, give it sudo access, then re-run the script as that user:
        useradd -m -g users -G wheel <username>
        passwd <username>
        EDITOR=nano visudo     # uncomment: %wheel ALL=(ALL:ALL) ALL
        su - <username>
EOF
        exit 1
    fi

    has pacman || die "pacman not found: this script is meant for Arch/Arch-based distros."

    # sudo cannot be installed from a non-root shell
    has sudo || die "sudo is not installed. From a root shell run 'pacman -Sy sudo', then re-run this script."

    # ask for the password once; the timestamp is refreshed by later sudo calls
    sudo -v || die "The current user cannot run sudo (not in the 'wheel' group?)."

    if [[ "$SRC" != "$HOME/dotfiles" ]]; then
        _warning "The repo is expected in $HOME/dotfiles (found in $SRC)"
        confirm "Continue anyway?" || exit 1
    fi

    local choice
    read -r -p "Machine type: 1=desktop, 2=laptop " choice
    case "$choice" in
        1) MACHINE="desktop" ;;
        2) MACHINE="laptop" ;;
        *) die "Invalid machine type" ;;
    esac
    _info "Machine mode: $MACHINE"
}

# ---------------------------------------------------------------------------- #
#                                   PACKAGES                                   #
# ---------------------------------------------------------------------------- #
install_base() {
    _step "System update + base packages (base-devel, stow, git, unzip)"
    sudo pacman -Syu --needed base-devel stow git unzip || die "System update failed"
}

install_yay() {
    if has yay; then
        _info "yay already installed"
        return
    fi
    _step "Installing yay"
    local tmp
    tmp=$(mktemp -d)
    git clone --depth 1 https://aur.archlinux.org/yay.git "$tmp" \
        && (cd "$tmp" && makepkg -si --noconfirm)
    rm -rf "$tmp"
    has yay || die "Failed to install yay, see output above."
    _info "yay installed successfully"
}

install_oh_my_posh() {
    if has oh-my-posh; then
        _info "oh-my-posh already installed"
        return
    fi
    _step "Installing oh-my-posh"
    mkdir -p "$HOME/.local/bin"
    curl -fsSL https://ohmyposh.dev/install.sh | bash -s -- -d "$HOME/.local/bin" \
        || _error "Failed to install oh-my-posh"
}

install_packages() {
    _step "Verifying required packages"
    install_list packages.txt sudo pacman
    install_list packages.aur.txt yay
    if [[ "$MACHINE" == desktop ]]; then
        install_list packages.desktop.txt sudo pacman
        install_list packages.aur.desktop.txt yay
    fi
}

# ---------------------------------------------------------------------------- #
#                                  DOTFILES                                    #
# ---------------------------------------------------------------------------- #
# stow a package of config/ into ~; existing files that would conflict
# (files or foreign symlinks) are moved to $BACKUP_DIR first
stow_pkg() {
    local pkg="$1" rel
    while IFS= read -r rel; do
        # skip absent targets and targets already resolving to the repo
        [[ -e "$HOME/$rel" || -L "$HOME/$rel" ]] || continue
        [[ "$(realpath -m "$HOME/$rel")" == "$(realpath -m "$SRC/config/$pkg/$rel")" ]] && continue
        mkdir -p "$BACKUP_DIR/$(dirname "$rel")"
        mv "$HOME/$rel" "$BACKUP_DIR/$rel" && _warning "backed up ~/$rel -> $BACKUP_DIR/"
    done < <(cd "$SRC/config/$pkg" && find . \( -type f -o -type l \) -printf '%P\n')

    if stow --dir "$SRC/config" --target "$HOME" --restow "$pkg" >> "$LOG_FILE" 2>&1; then
        _info "stow: $pkg"
    else
        _error "stow: failed to install '$pkg', see $LOG_FILE"
    fi
}

stow_user_packages() {
    _step "Deploying dotfiles (stow -> $HOME)"
    local dir pkg
    for dir in "$SRC"/config/*/; do
        pkg=$(basename "$dir")
        # noctalia has one variant per machine type
        [[ "$pkg" == noctalia-* && "$pkg" != "noctalia-$MACHINE" ]] && continue
        stow_pkg "$pkg"
    done
}

deploy_etc_files() {
    _step "Deploying /etc files"
    local f
    for f in locale.conf locale.gen sddm.conf; do
        # 'install' replaces an existing file or symlink
        sudo install -Dm644 "$SRC/etc/$f" "/etc/$f" 2>> "$LOG_FILE" \
            && _info "/etc/$f deployed" || _error "failed to deploy /etc/$f"
    done
}

# ---------------------------------------------------------------------------- #
#                                SYSTEM SETUP                                  #
# ---------------------------------------------------------------------------- #
setup_locale() {
    _step "Generating locales"
    sudo locale-gen >> "$LOG_FILE" 2>&1 && _info "locales generated" || _warning "locale-gen failed"
}

setup_sddm() {
    _step "Configuring SDDM"
    sudo mkdir -p /usr/share/sddm/themes
    sudo cp -r "$SRC/themes/sddm/abstractdark-sddm-theme" /usr/share/sddm/themes/ \
        && _info "SDDM theme installed" || _error "Failed to install SDDM theme"

    grep -q "Current=abstractdark-sddm-theme" /etc/sddm.conf 2>/dev/null \
        || _warning "/etc/sddm.conf does not point to abstractdark-sddm-theme"

    if confirm "Set X11 keyboard layout to 'ch' (localectl set-x11-keymap ch)?"; then
        sudo localectl set-x11-keymap ch && _info "X11 keyboard: ch"
    fi
}

setup_grub() {
    _step "Configuring GRUB (yorha theme)"
    if [[ ! -f /etc/default/grub || ! -d /boot/grub ]]; then
        _warning "GRUB not found, skipping"
        return
    fi

    local res
    read -r -p "GRUB theme resolution? (1=1920x1080, 2=2560x1440, 3=3840x2160, other=skip) " res
    case "$res" in
        1) res=1920x1080 ;;
        2) res=2560x1440 ;;
        3) res=3840x2160 ;;
        *) _warning "GRUB theme skipped"; return ;;
    esac

    local dest=/boot/grub/themes/yorha
    sudo mkdir -p "$(dirname "$dest")"
    sudo rm -rf "$dest"
    sudo cp -r "$SRC/themes/grub/yorha-$res" "$dest" || { _error "Failed to copy GRUB theme"; return; }
    _info "GRUB theme ($res) copied to $dest"
    set_conf /etc/default/grub GRUB_THEME "\"$dest/theme.txt\""

    if confirm "Regenerate GRUB config (grub-mkconfig -o /boot/grub/grub.cfg)?"; then
        sudo grub-mkconfig -o /boot/grub/grub.cfg >> "$LOG_FILE" 2>&1 \
            && _info "grub.cfg regenerated" || _error "grub-mkconfig failed"
    fi
}

setup_makepkg() {
    _step "MAKEFLAGS in /etc/makepkg.conf"
    # literal $(nproc): makepkg.conf is sourced by bash at build time
    set_conf /etc/makepkg.conf MAKEFLAGS '"--jobs=$(nproc)"'
}

setup_shell() {
    _step "Shell + fonts"
    local zsh
    zsh=$(command -v zsh) || { _warning "zsh not installed, skipping"; zsh=""; }
    if [[ -n "$zsh" && "$(getent passwd "$USER" | cut -d: -f7)" != "$zsh" ]]; then
        confirm "Change $USER's shell to zsh?" && chsh -s "$zsh" && _info "Shell -> zsh"
    else
        _info "Shell already zsh"
    fi

    export PATH="$HOME/.local/bin:$PATH"
    if fc-list | grep -qi "JetBrainsMono Nerd"; then
        _info "JetBrainsMono Nerd Font already installed"
    elif has oh-my-posh && oh-my-posh font install JetBrainsMono >> "$LOG_FILE" 2>&1; then
        _info "JetBrainsMono Nerd Font installed"
    else
        _warning "Failed to install JetBrainsMono Nerd Font (install it manually if needed)"
    fi
}

setup_services() {
    _step "Enabling services"
    enable_unit system sddm.service
    enable_unit user hyprpolkitagent.service
    enable_unit user ssh-agent.socket
    enable_unit user pipewire.socket
    enable_unit user pipewire-pulse.socket
    enable_unit user wireplumber.service
    pacman -Q input-remapper-git >/dev/null 2>&1 && enable_unit user input-remapper.service
    [[ "$MACHINE" == laptop ]] && enable_unit system upower.service
}

final_notes() {
    _step "Done! Remaining manual steps:"
    cat <<EOF

    - configure nextcloud / keepassxc (retrieve your data)
    - retrieve your SSH keys
    - BTRFS/snapper: add 'grub-btrfs-overlayfs' at the end of the HOOKS array
      in /etc/mkinitcpio.conf, then run 'sudo mkinitcpio -P'
    - boot options (if needed, in GRUB_CMDLINE_LINUX_DEFAULT in /etc/default/grub):
      amdgpu.ppfeaturemask=0x4000  (GPU fan control, see README)
      split_lock_detect=off        (disable split lock detection)
    - polkit: see README (bypass password prompt)

    Full log: $LOG_FILE
EOF
    [[ -d "$BACKUP_DIR" ]] && _warning "Conflicting configs were backed up in $BACKUP_DIR"
}

# ---------------------------------------------------------------------------- #
#                                     MAIN                                     #
# ---------------------------------------------------------------------------- #
main() {
    : > "$LOG_FILE"
    _info "Log: $LOG_FILE"

    preflight
    install_base
    install_yay
    install_oh_my_posh
    install_packages
    stow_user_packages
    deploy_etc_files
    setup_locale
    setup_sddm
    setup_grub
    setup_makepkg
    setup_shell
    setup_services
    final_notes
}

main "$@"
