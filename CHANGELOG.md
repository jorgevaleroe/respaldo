# Changelog · Cambios

## 0.2.4 · 2026-12-23

**English**
- Backups stored only in iCloud are now fully downloaded before being read. A slow download no longer makes restore or the weekly check fail as if the backup were damaged.
- Clear messages when iCloud does not respond or there is not enough space to download the backup.
- The app is now signed with a Developer ID and notarized by Apple: no more "Open Anyway".

**Español**
- Las copias que solo están en iCloud se descargan enteras antes de leerlas. Una descarga lenta ya no hace fallar la restauración ni la prueba semanal como si la copia estuviera dañada.
- Mensajes claros cuando iCloud no responde o no hay sitio para descargar la copia.
- La app ya va firmada con Developer ID y notarizada por Apple: se acabó el «Abrir igualmente».

**Updating · Al actualizar:** macOS may ask again for Keychain access because the signature changed: choose Always Allow. · macOS puede volver a pedir permiso para el Llavero porque ha cambiado la firma: pulsa Permitir siempre.

## 0.2.3 · 2026-12-22

**English**
- Changing the password or turning encryption on/off now starts a new full backup, so later backups can be restored normally.
- An encrypted backup is no longer made without the recovery key if the Keychain does not give it: it fails and says why.
- Two folders with the same name no longer share a destination folder.
- A tampered manifest can no longer make restore create files outside the restore folder.
- New app icon, drawn from scratch.
- The GPL-3.0 and zstd licenses are included inside the app.

**Español**
- Cambiar la contraseña o activar o quitar el cifrado inicia una copia completa nueva, para que las siguientes se puedan restaurar con normalidad.
- Ya no se hace una copia cifrada sin clave de recuperación si el Llavero no la entrega: falla y dice por qué.
- Dos carpetas con el mismo nombre ya no comparten carpeta en el destino.
- Un manifiesto manipulado ya no puede hacer que al restaurar se creen archivos fuera de la carpeta de restauración.
- Icono nuevo, dibujado desde cero.
- Las licencias GPL-3.0 y de zstd van dentro de la app.

**Install · Instalar:** macOS 15+. Not notarized: after the first attempt to open it, go to System Settings → Privacy & Security → Open Anyway. · No está notarizada: tras el primer intento de abrirla, ve a Ajustes del Sistema → Privacidad y seguridad → Abrir igualmente.

## 0.2.2 · 2026-12-22

First public release. · Primera versión pública.
