<p align="center"><img src="docs/img/icono.png" alt="Icono de Respaldo" width="128"></p>

<h1 align="center">Respaldo</h1>
<p align="center"><a href="README.md">English</a> · <b>Español</b></p>

Copias de seguridad clásicas para macOS: instantáneas con fecha (no sincronización) de las carpetas que elijas,
en iCloud Drive, en un disco o en un NAS, con cifrado opcional. App nativa en Swift, sin nada que instalar aparte.

<p align="center"><img src="docs/img/panel-menu.png" alt="Panel de Respaldo" width="440"></p>

> **Versión 0.2.2, en desarrollo.** El motor tiene pruebas automáticas, pero no todas las pantallas se han probado
> a fondo. No la uses como única copia de tus datos y comprueba de vez en cuando que puedes restaurar.

## Qué hace

- Una copia completa y después incrementales (solo lo que cambió).
- Verifica cada copia (SHA-256 por archivo) antes de darla por buena.
- Cifrado AES-256-GCM con contraseña y clave de recuperación.
- Restaura cualquier punto en el tiempo, siempre a una carpeta nueva.
- Réplica opcional en un segundo destino.
- Programación, pausa con batería o red limitada y prueba de restauración semanal.
- Nunca modifica tus carpetas de origen ni sobrescribe copias. En el destino solo borra sus restos `.partial`
  antiguos y, en iCloud Drive, libera el espacio local de las copias ya subidas (siguen en iCloud).

## Qué no se copia

- **Excluido de serie:** cualquier carpeta llamada `node_modules`, `.venv`, `venv`, `__pycache__`, `Pods`, `.next`,
  `dist`, `build`, `.build`, `target`, `DerivedData`, `.gradle`, `.cache`, `.parcel-cache`, `.turbo` o `.Trash`, a
  cualquier profundidad, y los `.DS_Store`. **Revisa las exclusiones de cada carpeta** si guardas cosas tuyas con
  esos nombres.
- No se guardan las etiquetas del Finder, atributos extendidos, resource forks, ACL ni carpetas vacías.

## Descargar

Necesitas **macOS 15 (Sequoia) o posterior**, en Apple Silicon o Intel.

1. Descarga `Respaldo.zip` desde [Releases](../../releases/latest), descomprímelo y mueve `Respaldo.app` a Aplicaciones.
2. La app **no está notarizada por Apple**, así que macOS la bloquea la primera vez. Intenta abrirla, ve a
   **Ajustes del Sistema → Privacidad y seguridad** y pulsa **Abrir igualmente**.

Si prefieres no confiar en un binario, compílala tú.

## Compilar

Con las herramientas de desarrollo de Apple instaladas:

```sh
./build.sh      # genera build/Respaldo.app
swift test      # pruebas (algunas montan imágenes de disco temporales)
```

## Importante

Si pierdes la contraseña **y** la clave de recuperación, las copias cifradas no se pueden recuperar.

## Licencia

[GPL-3.0](LICENSE) © 2026 jorgevaleroe. Sin ninguna garantía.

Incluye [zstd](https://github.com/facebook/zstd) 1.5.7, de Meta Platforms, bajo [licencia BSD](Sources/CZstd/LICENSE).
