/* iPXE config/local/nap.h for the usbboot loaders (rk1-, cm4-usbboot-loader.build.sh)
 *
 * NAP_EFI's cpu_nap() is a WFI on arm64. U-Boot's EFI runs without
 * interrupts, nothing wakes the CPU: every getkey() with a timeout
 * (prompt, the shell's line editor) hangs forever. Busy poll instead.
 */
#undef NAP_EFI
#define NAP_NULL
