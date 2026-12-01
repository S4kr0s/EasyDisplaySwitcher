# Security

## Supported versions

Only the latest release gets security fixes.

## Reporting a vulnerability

Please don't open a public issue. Use GitHub's private vulnerability reporting on this repository
(Security → Report a vulnerability). You'll get an answer within a week.

EasyDisplaySwitcher talks to monitors over DDC/CI (I2C through IOKit) and registers global shortcuts with Carbon.
It needs no special permission. Its only network traffic is the Sparkle update check against GitHub Releases.
