import subprocess
from pathlib import Path

fontUse = '''
  fonts:
    - family: font
      fonts:
        - asset: fonts/NotoSansSC-Regular.ttf
'''


def build():
    pubspec = Path('pubspec.yaml')
    content = pubspec.read_bytes()
    version = next(line for line in content.decode('utf-8').splitlines()
                   if line.startswith('version:')).split(':', 1)[1].split('+')[0].strip()
    try:
        pubspec.write_bytes(content + fontUse.encode('utf-8'))
        subprocess.run(['flutter', 'build', 'windows'], shell=True, check=True)
    finally:
        pubspec.write_bytes(content)

    subprocess.run(['tar', '-a', '-c', '-f',
                    f'build/windows/PicaComic-{version}-windows.zip',
                    '-C', 'build/windows/x64/runner/Release', '.'], check=True)

    template = Path('windows/build.iss')
    original = template.read_bytes()
    installer = original.decode('utf-8').replace('{{version}}', version)
    installer = installer.replace('{{root_path}}', str(Path.cwd()))
    try:
        template.write_bytes(installer.encode('utf-8'))
        subprocess.run(['iscc', 'windows/build.iss'], check=True)
    finally:
        template.write_bytes(original)


if __name__ == '__main__':
    build()
