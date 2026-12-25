module JNR
  module SolidDoctor
    # One entry per kind of problem. :order is the order "Fix All" works in.
    TYPES = {
      nested: {
        title: 'Nested group / component', color: [0, 170, 170], order: 0, fixable: true,
        what: 'There is another group or component inside this one.',
        why: 'A SketchUp solid may only contain faces and edges.',
        fix: '"Combine into one solid" merges everything inside into a single solid and removes the buried parts. ' \
             '"Move them out" keeps the objects separate and puts them next to this one.',
        manual: 'To combine: explode the inner objects, intersect the faces and delete the parts inside. ' \
                'To separate: Edit > Cut, close the group, then Edit > Paste In Place.'
      },
      split: {
        title: 'Unjoined edge (T-junction)', color: [150, 100, 40], order: 1, fixable: true,
        what: 'A corner point touches the middle of an edge without being joined to it.',
        why: 'It leaves a zero-width crack, so the surface is not closed.',
        fix: 'Splits that one edge at the touching point so the faces join.',
        manual: 'Draw a short line from the point along the edge to force SketchUp to split it.'
      },
      seam: {
        title: 'Open seam (edges not welded)', color: [0, 130, 60], order: 1.3, fixable: true,
        what: 'Two edges lie exactly on top of each other without being joined.',
        why: 'It looks closed, but each edge touches only one face, so the surface leaks.',
        fix: 'Welds each pair into one edge. No face is added or deleted.',
        manual: 'Select the geometry, make it a group, then explode that group to force SketchUp to merge the edges.'
      },
      gap: {
        title: 'Small gap between lines', color: [60, 200, 40], order: 1.6, fixable: true, preview: true,
        what: 'Two loose line ends almost touch (5 mm or less).',
        why: 'The outline is not closed, so SketchUp cannot make a face there.',
        fix: 'Draws only the short dashed line shown in the model. Check it first: "Fix all" never draws it.',
        manual: 'Use the Line tool (L) to join the two ends.'
      },
      flap: {
        title: 'Stray face (flap)', color: [235, 40, 160], order: 2, fixable: true,
        what: 'A face sticks out of the shape, or floats alone, and encloses no volume.',
        why: 'Some of its edges touch only one face, or an edge ends up with three faces.',
        fix: 'Deletes only this face and the edges that belong to nothing else.',
        manual: 'Select the face and press Delete, then delete its leftover edges.'
      },
      hole: {
        title: 'Hole (missing face)', color: [230, 30, 30], order: 3, fixable: true,
        what: 'A gap in the surface: these edges touch only one face.',
        why: 'A solid must be watertight. Every edge needs exactly two faces.',
        fix: 'Adds only the missing face(s) along the highlighted edges, using the neighbouring material.',
        manual: 'Trace over one highlighted edge with the Line tool (L) to make SketchUp create the face.'
      },
      crossing: {
        title: 'Overlap with no cut line', color: [0, 90, 200], order: 3.5, fixable: true,
        what: 'Surfaces pass through each other, but there is no edge where they meet.',
        why: 'Without that edge nothing can tell the inside parts from the outside, so they cannot be cut or joined.',
        fix: 'Joins the overlapping shapes into one solid with SketchUp\'s own solid tools. The buried parts are removed. ' \
             'The dashed line shows where they meet.',
        manual: 'Open the group, select everything, right-click > Intersect Faces > With Selection. Then delete the parts inside.'
      },
      open: {
        title: 'Open border (needs manual repair)', color: [255, 90, 60], order: 4, fixable: false,
        what: 'These edges touch only one face and do not form a closed outline.',
        why: 'The surface is open here and there is no obvious face to add.',
        fix: 'Cannot be repaired automatically without guessing your design.',
        manual: 'Zoom in, look for small gaps, and draw lines until the outline closes and a face appears.'
      },
      internal: {
        title: 'Internal face', color: [140, 60, 220], order: 5, fixable: true,
        what: 'A face inside the volume, such as a leftover partition.',
        why: 'Its edges are shared by three or more faces.',
        fix: 'Deletes only the inside face. The outer shell stays untouched.',
        manual: 'Turn on View > Hidden Geometry or X-Ray, select the inside face and delete it.'
      },
      stray: {
        title: 'Stray edge', color: [245, 140, 0], order: 6, fixable: true,
        what: 'A line that is not part of any face.',
        why: 'Edges without faces stop SketchUp from treating the object as a solid.',
        fix: 'Erases only this line.',
        manual: 'Select the line and press Delete.'
      },
      reversed: {
        title: 'Reversed face', color: [35, 100, 235], order: 7, fixable: true,
        what: 'The back side of the face points outward.',
        why: 'SketchUp may still call it solid, but 3D printing, volume and export tools get it wrong.',
        fix: 'Flips only this face and keeps the visible material on the outside.',
        manual: 'Right-click the face > Reverse Faces.'
      },
      buried: {
        title: 'Shape buried inside another', color: [0, 120, 110], order: 6.5, fixable: true, preview: true,
        what: 'A closed shape lies completely inside another one.',
        why: 'SketchUp calls it solid but counts the inside twice. Printers and other software may fill it, hollow it or refuse it.',
        fix: 'Only you know which is right. "Make it hollow" leaves an empty space there. "Fill it in" removes the inner shape. "Fix all" does neither.',
        manual: 'For a hollow, select the inner faces and use Reverse Faces. To fill it, select the inner shape and delete it.'
      },
      pinch: {
        title: 'Shared edge between volumes', color: [215, 175, 0], order: 8, fixable: false,
        what: 'Two separate volumes touch along one edge (four or more faces meet there).',
        why: 'An edge of a solid can belong to only two faces.',
        fix: 'Needs a design decision, so it is not changed automatically.',
        manual: 'Split into two groups, or move one part slightly so they overlap or separate.'
      },
      corner: {
        title: 'Touching at one corner only', color: [170, 120, 0], order: 8.5, fixable: false,
        what: 'Two parts meet in a single point, with nothing else holding them together.',
        why: 'SketchUp may call it solid, but there is no real connection. Printers and other software may refuse it.',
        fix: 'Needs a design decision, so it is not changed automatically.',
        manual: 'Move one part so they overlap or separate clearly, or make them two groups.'
      },
      image: {
        title: 'Image inside the object', color: [120, 120, 120], order: 9, fixable: false,
        what: 'An imported image is inside the group or component.',
        why: 'A solid may only contain faces and edges.',
        fix: 'Not changed automatically, so your image is not lost.',
        manual: 'Select the image, Edit > Cut, close the group, then Edit > Paste In Place.'
      }
    }.freeze
  end
end
