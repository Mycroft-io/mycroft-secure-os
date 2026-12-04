// runs when a launcher is added to a panel: the mycroft shield instead of the kde logo
if (applet.readConfig("icon", "start-here-kde") == "start-here-kde") {
    applet.currentConfigGroup = ["General"]
    applet.writeConfig("icon", "mycroft-shield");
}
