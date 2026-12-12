# LAN access

[日本語](../ja/lan.md) · [README](../../README.md)

## Enable LAN access

![LAN access controls with the Enable LAN access checkbox below the password check](../screenshots/lan-en.png)

LAN access starts disabled. For a new site, start it on this Mac and change the initial administrator password in Redmine. Then open **LAN access** in the site details, select **Enable LAN access**, and choose **Save LAN settings**. Restart the site to apply the saved settings.

**Publish to the same network (automatic)** uses the IPv4 address and netmask of this Mac’s Wi-Fi or Ethernet interface at startup. Choose an interface if the automatic selection is unsuitable. The app assigns the port when you save. Under **Advanced settings → Configure manually**, you can specify the listen address, port, and allowed IP addresses or CIDRs.

Use **URL for other devices** from the running site on a device on the same LAN. The site details distinguish **Currently accessible URLs** from **Settings for the next start**. LAN access uses unencrypted HTTP.

If the saved settings enable LAN publishing and the startup check cannot confirm that the initial administrator password has changed, Redmine runs on this Mac only. In **LAN access**, use **Open Redmine Password Page**, change it, then choose **Recheck LAN Publishing** and restart. Use **Disable LAN Publishing** to return to local-only use.

## Firewall and connection checks

Check that the other device can reach the selected interface on the same IPv4 subnet or from an explicitly allowed address. In macOS firewall settings, allow incoming connections for the site’s Apache server if prompted. Check the port, client-side local-network permission, and Wi-Fi client isolation if the saved URL still fails. **Service logs** shows startup and access errors. See [Setup and everyday use](setup.md#logs-and-troubleshooting).

## Run alongside Local Web Stack

Local Redmine Server can run alongside Local Web Stack 1.1.0. Use separate data and local environment folders for the two apps. Local Redmine Server’s automatic port range is `39200–39999`; Local Web Stack uses `49152–65535`. Check that any manual port is free. To move a site between the apps, use the [migration guide](migration.md#local-web-stack-110).
