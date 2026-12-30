# upgrade-misp
Shell script to upgrade MISP from version 2.5 to 3.0 
# upgrade-misp-3.0.sh - upgrade a MISP 2.5 server installation to MISP 3.0
#
# Follows the upstream procedure:
#   https://www.misp-project.org/2026/12/10/misp.3.0.0.released.html/#upgrading-from-misp-25
#   https://github.com/MISP/MISP/blob/3.0/docs/UPGRADE.md
#   https://github.com/MISP/MISP/blob/3.0/docs/background-jobs-migration-guide.md
#
# THE UPGRADE IS ONE-WAY. MISP 2.5 cannot use a converted database. The only
# rollback is the backup that this script takes. Rehearse on a copy first.
#
# Supported : Ubuntu 24.04 / 26.04, Debian 12 / 13, MariaDB >= 10.11 or
#             MySQL >= 8.4, Apache (mod_php or PHP-FPM) or nginx (PHP-FPM).
# Refused   : Docker, PostgreSQL, RHEL. The script never upgrades the operating
#             system or the database server; it stops and says so instead.
#
# Usage:
#   sudo ./upgrade-misp-3.0.sh --check     # preflight only, changes nothing
#   sudo ./upgrade-misp-3.0.sh             # inside tmux or screen
#   sudo ./upgrade-misp-3.0.sh --help
