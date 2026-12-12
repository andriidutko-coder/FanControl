#!/bin/bash
pkill -x FanControl
sudo launchctl bootout system /Library/LaunchDaemons/local.fancontrol.helper.plist
sudo rm -rf /Library/LaunchDaemons/local.fancontrol.helper.plist /Library/PrivilegedHelperTools/local.fancontrol.helper "/Library/Application Support/FanControl" /Applications/FanControl.app
rm -f ~/Library/LaunchAgents/local.fancontrol.plist
echo "Видалено"
