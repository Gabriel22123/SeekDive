# One local application identity for iterative builds and packaging.
app_name=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleName' Info.plist)
version=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' Info.plist)
target="Release/$app_name.app"
bundle="$PWD/$target"
