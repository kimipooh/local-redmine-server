# LAN access

[日本語](../ja/lan.md) · [README](../../README.md)

## Enable LAN access

![Local and LAN URLs reach separate ports on the Mac running Redmine](../../Sources/LocalWebStack/Resources/en.lproj/diagram-lan-access.svg)

![LAN access controls with the Enable LAN access checkbox below the password check](../screenshots/lan-en.png)

On the Mac running Redmine, use **Open Site** or `http://localhost:<port>`. The port is the number after the colon. On another device, localhost means that device itself. Use **URL for other devices**, `http://<Mac IP address>:<LAN port>`, from **Currently accessible URLs**. The local and LAN ports differ. Automatic mode assigns the LAN port when you save and selects the interface address at startup. Automatic ports come from 39200–39999.

1. LAN access is off by default. For a new site, sign in locally and change the initial administrator password. In site details open **LAN access**, select **Enable LAN access** and choose **Save LAN settings**. Restart the site.
2. Automatic mode allows the selected network interface’s IPv4 subnet. To specify the range yourself, use **Advanced settings → Configure manually**. Enter this Mac’s listen address, a free port and allowed client addresses or ranges (CIDRs). Save and restart after changes.
3. Allow incoming Apache connections in the Mac firewall if prompted. Test the current LAN URL on an allowed device on the same network. Use only a trusted LAN. HTTP is unencrypted. The app has no relay or remote-access feature. In manual mode, clients on other networks can reach the listening address if the network routes traffic to it and their addresses are allowed.
4. To return to local use, choose **Disable LAN Publishing**, restart and check the current URLs again.

For a new site, if the saved settings enable LAN publishing and the startup check cannot confirm that the initial administrator password has changed, Redmine runs on this Mac only. Change the password, choose **Recheck LAN Publishing** and restart.

If sign-in fails both locally and over the LAN, check backup progress in site details. If the site shows **Paused for backup**, wait for Redmine to resume and reconnect. The pause depends on the amount of data and the environment.

## Firewall and connection checks

Check that the other device can reach the selected interface on the same IPv4 subnet or from an explicitly allowed address. In macOS firewall settings, allow incoming connections for the site’s Apache server if prompted. Check the port, client-side local-network permission, and Wi-Fi client isolation if the saved URL still fails. **Service logs** shows startup and access errors. See [Troubleshooting](troubleshooting.md).

## Run alongside Local Web Stack

Local Redmine Server can run alongside Local Web Stack 1.1.0. Give each app its own Data Folder and Local Environment Folder. Local Redmine Server’s automatic port range is `39200–39999`; Local Web Stack uses `49152–65535`. Check that any manual port is free. To move a site between the apps, use the [migration guide](migration.md#local-web-stack-110).
