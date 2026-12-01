//
// Copyright 2026 Element Creations Ltd.
//
// SPDX-License-Identifier: AGPL-3.0-only OR LicenseRef-Element-Commercial.
// Please see LICENSE files in the repository root for full details.
//

import Foundation

struct StaticLocationData: Hashable {
    let sender: TimelineItemSender
    let geoURI: GeoURI
    let kind: StaticLocationKind
    let timestamp: Date
    let isPrivacyControlled: Bool

    init(sender: TimelineItemSender,
         geoURI: GeoURI,
         kind: StaticLocationKind,
         timestamp: Date,
         isPrivacyControlled: Bool = false) {
        self.sender = sender
        self.geoURI = geoURI
        self.kind = kind
        self.timestamp = timestamp
        self.isPrivacyControlled = isPrivacyControlled
    }
}
