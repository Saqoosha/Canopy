#!/usr/bin/env -S uv run --script
# /// script
# dependencies = ["pillow", "numpy", "scipy"]
# ///
"""Cut the canopy out of images/appiconbase.png into the AppIcon.icon layer.

The background gradient lives in AppIcon.icon/icon.json. Run after changing the artwork:
  uv run scripts/extract_icon_layer.py
"""

from pathlib import Path

import numpy as np
from PIL import Image
from scipy import ndimage

root = Path(__file__).parent.parent
source = np.asarray(Image.open(root / "images/appiconbase.png").convert("RGB")).astype(float)

# The background is a vertical gradient, so each row's edges give its colour.
background = np.median(np.concatenate([source[:, :24], source[:, -24:]], axis=1), axis=1)
background = ndimage.gaussian_filter1d(background, 4, axis=0)[:, None, :]

# Distance from the row's background, not hue: the cloth's highlighted rim is nearly white.
distance = np.linalg.norm(source - background, axis=-1)
labels, _ = ndimage.label(distance > 150)
canopy = labels == np.argmax(np.bincount(labels.ravel())[1:]) + 1
solid = ndimage.binary_erosion(ndimage.binary_fill_holes(canopy), iterations=1)

# Edge pixels mix the nearest solid cloth colour with the background; solve for the share.
nearest = ndimage.distance_transform_edt(~solid, return_distances=False, return_indices=True)
cloth = source[nearest[0], nearest[1]]
span = cloth - background
alpha = np.clip(((source - background) * span).sum(-1) / (span**2).sum(-1), 0, 1)
alpha[~ndimage.binary_dilation(solid, iterations=4)] = 0
alpha[alpha < 0.03] = 0
alpha[solid] = 1

rgb = np.where(solid[..., None], source, cloth)
out = root / "Sources/Canopy/AppIcon.icon/Assets/canopy.png"
out.parent.mkdir(parents=True, exist_ok=True)
rgba = np.dstack([rgb, alpha * 255]).round().astype(np.uint8)
Image.fromarray(rgba, "RGBA").save(out, optimize=True)
print(f"{out.relative_to(root)}; icon.json gradient: {background[0, 0].round()} to {background[-1, 0].round()}")
