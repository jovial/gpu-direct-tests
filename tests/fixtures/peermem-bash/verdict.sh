# tools/peermem-check.sh's verdict before it moved to gpudirect.peermem (from d9e7f38).
# tests/test_peermem_equiv.py checks the Python port gives the same answers.
REBUILD="sudo dkms build --force nvidia/${NV:-<version>} -k $KVER && sudo dkms install --force nvidia/${NV:-<version>} -k $KVER && sudo modprobe nvidia_peermem"
ACTION=""
DISAGREE=0
grep -q "disagrees about version of symbol $SYM" <<<"${km:-}" && DISAGREE=1
if [[ ${#MISSING_TOOLS[@]} -gt 0 || $PREAD -eq 0 || ($OFED_IB -eq 1 && $IREAD -eq 0) ]]; then
    bad "Couldn't read the compressed kernel modules, so there's no verdict"
    if [[ ${#MISSING_TOOLS[@]} -gt 0 ]]; then
        say "Missing: ${!MISSING_TOOLS[*]}. Install it (sudo apt install ${!MISSING_TOOLS[*]}) and re-run"
    fi
elif [[ $DISAGREE -eq 1 && ( -z $PCRC || -z $ICRC ) && $LOADED_OK -eq 1 ]]; then
    bad "The kernel says nvidia_peermem 'disagrees about version of symbol $SYM', so both modules have it, but this tool read: expects '${PCRC:-none}', exports '${ICRC:-none}'"
    say "So reading the module files went wrong here: no verdict. Please report the output of: readelf -sW <decompressed $EXPMOD.ko> | grep $SYM"
elif [[ $OFED_IB -eq 0 ]]; then
    bad "The ib_core for $KVER is the inbox one: OFED's kernel modules aren't installed for this kernel"
    say "Fix: install/build OFED's kernel part for $KVER (install-deps.sh does), then reboot"
elif [[ $LOADED_OK -eq 0 || $INITRD_BAD -eq 1 ]]; then
    [[ $LOADED_OK -eq 0 ]] && bad "The loaded $EXPMOD isn't the installed OFED one"
    [[ $INITRD_BAD -eq 1 ]] && bad "The initramfs has a different $EXPMOD from the installed one, so it's the one that loads at boot"
    if [[ $INITRD_BAD -eq 1 || $INITRD -ot $IB ]]; then
        say "Fix: sudo update-initramfs -u -k $KVER, then reboot (the initramfs predates the installed $EXPMOD)"
    else
        say "Fix: reboot"
    fi
elif [[ -z $ICRC ]]; then
    bad "The installed $EXPMOD doesn't export $SYM: this OFED has no peer-memory support. Use DMA-BUF, or an OFED with peer memory"
elif [[ -z $PCRC ]]; then
    bad "nvidia_peermem was built without OFED's peer-memory API (built before OFED was installed)"
    if [[ $UCRC == "$ICRC" ]]; then say "Fix (the build will find OFED's symbols now): $REBUILD"; ACTION=rebuild
    else say "And $USED doesn't match the installed $EXPMOD either: see the Module.symvers list above"; fi
elif [[ $STALE_BUILD -eq 1 && $PCRC != "$ICRC" ]]; then
    bad "nvidia_peermem expects $PCRC, but the installed OFED $EXPMOD exports $ICRC"
    say "DKMS last compiled it before OFED was installed or last updated; every 'dkms install --force' since just reinstalled that old build."
    if [[ -n $UCRC && $UCRC == "$ICRC" ]]; then
        say "$USED has the installed OFED's version ($ICRC), so compiling it again fixes this: $REBUILD"
    else
        note "But $USED has ${UCRC:-no $SYM}, not $ICRC: rebuild anyway, and if it still fails, reinstall mlnx-ofed-kernel-dkms"
        say "  $REBUILD"
    fi
    ACTION=rebuild
elif [[ $PCRC == "$ICRC" ]]; then
    good "nvidia_peermem matches the installed OFED $EXPMOD ($PCRC)"
    say "So $SYM isn't why it fails. Try: sudo modprobe nvidia_peermem; sudo dmesg | tail"
elif [[ -n $UCRC && $UCRC == "$ICRC" && ${DKB:-$PK} -ot $USED ]]; then
    bad "nvidia_peermem expects $PCRC, but the installed OFED $EXPMOD exports $ICRC"
    say "$USED (what a rebuild uses) has $ICRC and changed after nvidia_peermem was built (OFED updated since), so a rebuild should fix it: $REBUILD"
    ACTION=rebuild
else
    # Which Module.symvers the build really reads: one with nvidia_peermem's version, if any
    TARGET=$USED
    if [[ ${#BUILT_FROM[@]} -eq 1 ]]; then TARGET=${BUILT_FROM[0]}
    elif [[ ${#BUILT_FROM[@]} -gt 1 ]]; then TARGET=""; fi
    bad "nvidia_peermem expects $PCRC, but the installed OFED $EXPMOD exports $ICRC"
    if [[ ${#BUILT_FROM[@]} -gt 0 ]]; then
        say "nvidia_peermem's version is the one in: ${BUILT_FROM[*]}"
        [[ -n $USED && $UCRC != "$PCRC" ]] && say "(not $USED, where this tool expected the build to look: see the build log lines above)"
    else
        say "The Module.symvers the NVIDIA build should use (${USED:-none found}) has ${UCRC:-no $SYM}, and no Module.symvers for this kernel has $PCRC (other kernels' are only listed above)"
    fi
    if [[ -n $USED && $UCRC == "$ICRC" ]]; then
        say "$USED does match the installed $EXPMOD, but nvidia_peermem was built after it last changed, so the build doesn't read it."
    fi
    say "So every rebuild reproduces the mismatch: the build reads OFED symbols that aren't from the installed OFED."
    if [[ -n $GOOD_SV && -n $TARGET && $GOOD_SV -ef $TARGET ]]; then
        say "But $TARGET already has the installed OFED's version, so a real rebuild should pick it up (one that compiles, not just 'dkms install'): $REBUILD"
        ACTION=rebuild
    elif [[ -n $GOOD_SV && -n $TARGET ]]; then
        say "$GOOD_SV matches the installed $EXPMOD ($ICRC). Fix:"
        say "  sudo cp -a $TARGET $TARGET.orig"
        say "  sudo cp $GOOD_SV $TARGET"
        say "  $REBUILD"
        say "(or reinstall mlnx-ofed-kernel-dkms, which should regenerate /usr/src/ofa_kernel)"
        ACTION=copy
    elif [[ -n $GOOD_SV ]]; then
        say "$GOOD_SV matches the installed $EXPMOD ($ICRC), but several files have nvidia_peermem's version, so it's unclear which the build reads: see the build log lines above"
    else
        say "No Module.symvers for this kernel matches the installed $EXPMOD (a match listed above for another kernel, or without a kernel in its path, isn't used). Fix: reinstall OFED's kernel part (apt install --reinstall mlnx-ofed-kernel-dkms), then $REBUILD"
    fi
fi

