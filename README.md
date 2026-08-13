# Linux Server Security Bootstrap

Bootstrap idempotente para servidores Ubuntu 26.04 LTS x86_64. Instala y configura:

- SentinelOne 26.1.3.2
- ManageEngine UEMS Linux Agent (GlobalInfrastructure)
- Duo Unix (`pam_duo`) para autenticación SSH

Los tokens de SentinelOne y Duo, junto con la configuración de enrolamiento de ManageEngine, nunca se almacenan en GitHub. El instalador los lee en tiempo de ejecución desde Azure Key Vault `AzureDefaultTokensRepo` usando una identidad de mínimo privilegio almacenada en el servidor.

## Uso

```bash
git clone https://github.com/rovallec/linux-security-bootstrap.git
sudo bash linux-security-bootstrap/install.sh
```

No se requieren parámetros ni archivos adicionales. La identidad de Azure se aprovisiona previamente en los servidores autorizados como `/etc/server-bootstrap/azure.json` con permisos `0600`.

## Notas de seguridad

- El script exige `root`, Ubuntu y arquitectura x86_64.
- Verifica SHA-256 de ambos instaladores antes de ejecutarlos.
- Duo se configura sólo para SSH y conserva copias de seguridad de PAM/sshd.
- La configuración de `sshd` se valida antes de recargar el servicio.
- `failmode = safe` evita perder acceso si Duo no está disponible; cámbialo a `secure` si la política exige denegar acceso durante una interrupción de Duo.
