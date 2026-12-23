# Security

Please report a vulnerability privately: open this repository's Security tab on GitHub and choose "Report a vulnerability". Do not open a public issue for it.

Note that the config file is executed as bash, and `ENV_COMMAND` runs on every target that has it enabled, including code just pulled from the branch if the command calls scripts in the checkout. Only follow branches you trust.
