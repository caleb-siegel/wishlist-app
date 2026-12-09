/** @type {import('@bacons/apple-targets').Config} */
module.exports = {
  type: "share",
  name: "WishlistShare",
  displayName: "Gift Wishlist",
  bundleIdentifier: "com.calebsiegel.wishlist.share",
  deploymentTarget: "16.0",
  frameworks: ["SwiftUI", "UIKit", "UniformTypeIdentifiers", "WidgetKit"],
  entitlements: {
    "com.apple.security.application-groups": ["group.com.calebsiegel.wishlist"],
  },
};

