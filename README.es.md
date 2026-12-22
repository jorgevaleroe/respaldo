<p align="center"><img src="docs/img/icono.png" alt="Icono de Respaldo" width="128"></p>

<h1 align="center">Respaldo</h1>
<p align="center"><a href="README.md">English</a> · <b>Español</b></p>

<p align="center"><b>Copias de seguridad para tu Mac, verificadas y cifradas, en tu propio iCloud o disco.</b></p>

<p align="center"><a href="https://github.com/jorgevaleroe/respaldo/actions/workflows/ci.yml"><img src="https://github.com/jorgevaleroe/respaldo/actions/workflows/ci.yml/badge.svg" alt="Tests"></a> <a href="https://github.com/jorgevaleroe/respaldo/releases/latest"><img src="https://img.shields.io/github/v/release/jorgevaleroe/respaldo" alt="Release"></a> <a href="LICENSE"><img src="https://img.shields.io/badge/license-GPL--3.0-blue" alt="GPL-3.0"></a></p>

<p align="center"><a href="https://github.com/jorgevaleroe/respaldo/releases/latest/download/Respaldo.zip"><b>⬇ Descargar para macOS 15+</b></a></p>

<p align="center"><img src="docs/img/panel-menu.png" alt="Panel principal con tres carpetas protegidas" width="440"></p>

> **En desarrollo.** El motor tiene pruebas automáticas, pero no todas las pantallas se han probado a fondo. No la
> uses como única copia de tus datos y comprueba de vez en cuando que puedes restaurar.

## Por qué Respaldo

- **Copia, no sincronización.** Instantáneas con fecha: borrar un archivo hoy no lo borra de la copia de ayer.
- **Verificada.** Cada copia se vuelve a leer y se comprueba archivo a archivo (SHA-256) antes de darla por buena.
- **Tuya.** Sin cuentas ni servidores nuestros. Escribe en tu iCloud Drive, disco o NAS.
- **Cuidadosa.** Tus carpetas solo se leen. Las copias nunca se sobrescriben.

## Así se ve

*Pantallas capturadas de la app con datos de ejemplo.*

| 1. Elige qué proteger | 2. Mira cómo copia | 3. Recupera archivos |
|:---:|:---:|:---:|
| <img src="docs/img/asistente.png" alt="Asistente inicial" width="260"> | <img src="docs/img/progreso.png" alt="Copia en marcha" width="260"> | <img src="docs/img/restaurar.png" alt="Ventana de restaurar" width="260"> |

## Qué hace

- Una copia completa y después incrementales (solo lo que cambió).
- Cifrado AES-256-GCM con contraseña y clave de recuperación.
- Restaura cualquier punto en el tiempo, o solo los archivos que busques, siempre a una carpeta nueva.
- Réplica opcional en un segundo destino.
- Programación, pausa con batería o red limitada y prueba de restauración semanal.
- En el destino solo borra sus restos `.partial` antiguos y, en iCloud Drive, libera el espacio local de las copias
  ya subidas (siguen en iCloud).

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

## Comentarios y colaboración

- **¿Algo ha fallado?** [Informa del fallo](../../issues/new?template=bug.yml).
- **¿Echas algo en falta?** [Propón una idea](../../issues/new?template=idea.yml).
- **¿Una duda?** Pregunta en [Discussions](../../discussions).
- **¿Quieres enviar código?** Lee [CONTRIBUTING](CONTRIBUTING.md). Vale en inglés o en español.

## Licencia

[GPL-3.0](LICENSE) © 2026 jorgevaleroe. Sin ninguna garantía.

Incluye [zstd](https://github.com/facebook/zstd) 1.5.7, de Meta Platforms, bajo [licencia BSD](Sources/CZstd/LICENSE).

[CHANGELOG](CHANGELOG.md)
