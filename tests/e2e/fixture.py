"""Write a small template that follows the TemplateFlow 2.0 rules (strict, image content).

Usage: fixture.py DIR LABEL [VARIANT]   writes DIR/tpl-LABEL (VARIANT changes the T1w image)
"""

import json
import sys
from pathlib import Path

import nibabel as nb
import numpy as np

root, label = Path(sys.argv[1]), sys.argv[2]
variant = int(sys.argv[3]) if len(sys.argv) > 3 else 0
tpl = root / f'tpl-{label}'
tpl.mkdir(parents=True, exist_ok=True)
description = {
    'Identifier': label,
    'Name': f'The {label} template, a fixture of the intake test',
    'Authors': ['Esteban O'],
    'Curators': ['Ciric R'],
    'License': 'CC-BY-4.0',
    'ReferencesAndLinks': ['https://doi.org/10.1038/s41592-022-01681-2'],
    'RRID': 'RRID:SCR_008796',
    'Species': 'Homo sapiens',
    'BIDSVersion': '1.11.0',
    'TemplateFlowVersion': '2.0.0',
    'res': {'1': {'zooms': [1.0, 1.0, 1.0], 'shape': [10, 12, 10], 'origin': [-5.0, -6.0, -5.0]}},
}
(tpl / 'template_description.json').write_text(json.dumps(description, indent=2) + '\n')
(tpl / 'LICENSE').write_text(
    'SPDX-License-Identifier: CC-BY-4.0\n\nCreative Commons Attribution 4.0 International\n'
)
(tpl / 'README.md').write_text(
    f'# The {label} template\n\n'
    'An unbiased average of the T1-weighted images of 20 healthy adults (10 female, aged '
    '20 to 40 years), registered with symmetric diffeomorphic normalization over five '
    'iterations of template building. Images were bias-field corrected and skull-stripped '
    'before averaging. Not a real template: it exists to test the TemplateFlow intake.\n'
)
(tpl / 'CHANGES').write_text('2.0.0: first release\n')


def image(path, data):
    affine = np.diag([1.0, 1.0, 1.0, 1.0])
    affine[:3, 3] = (-5.0, -6.0, -5.0)
    img = nb.Nifti1Image(np.asarray(data), affine)
    img.header.set_sform(affine, 4)
    img.header.set_qform(affine, 4)
    img.header.set_xyzt_units('mm')
    img.to_filename(path)


image(tpl / f'tpl-{label}_res-1_T1w.nii.gz',
      np.arange(1200, dtype='int16').reshape((10, 12, 10)) + variant)
mask = np.zeros((10, 12, 10), dtype='uint8')
mask[2:8, 2:10, 2:8] = 1
image(tpl / f'tpl-{label}_res-1_desc-brain_mask.nii.gz', mask)
