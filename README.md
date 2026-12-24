# Solid Doctor for SketchUp

Finds out why a group or component is not solid, highlights each problem in the
model, and repairs it.

![Eight problems Solid Doctor finds: hole, stray face, internal face, reversed face, stray edge, open seam, small gap and overlap](docs/images/problems.png)

## What it does

- **Check Selection** lists the problems in one object: holes, stray faces and
  edges, internal and reversed faces, open seams, T-junctions, small gaps,
  overlaps and nested objects.
- **Fix all** repairs what can be repaired without guessing. One Undo reverses it.
- **Combine into one solid** joins the groups inside an object, or shapes that
  overlap, using SketchUp's own solid tools.
- **Check Whole Model** finds every object that needs repair.
- **Clean Model** removes leftover lines and faces.
- **About Solid Doctor** shows the version and author. They are also at the bottom
  of the panel.

### The panel

Each problem gets its own color, a plain explanation and a fix. The panel is shown
here with sample problems.

<img src="docs/images/panel.png" width="380" alt="The Solid Doctor panel listing a stray face and a hole, with Fix buttons">

### Joining shapes

![Two overlapping spheres: before, with the crossing found, and joined into one solid](docs/images/joining.png)

## Install

1. Download `dist/jnr_solid_doctor_1.4.3.rbz`.
2. In SketchUp, open **Extension Manager > Install Extension** and choose the file.
3. Restart SketchUp and open **Extensions > Solid Doctor**.

The extension is not signed. If it does not load, change the loading policy with
the gear icon in Extension Manager. Install it separately in each SketchUp version.

Needs SketchUp 2017 or newer.

## Good to know

- Save your model first, or try it on a copy. Repairs delete and replace geometry.
- Joining uses Union in SketchUp Pro and Outer Shell otherwise. Hollows are
  kept, but joining into a hollow needs Pro.
- A joined object comes back as a new group, even if it was a component.
- Stress tested in SketchUp Pro 2020 (version 1.4.3). Version 1.4.1 was confirmed in
  SketchUp 2027. Other versions have not been confirmed.

## For developers

In the Ruby Console, in an empty model:

```ruby
JNR::SolidDoctor.run_tests   # builds known shapes and checks the results
JNR::SolidDoctor.last_steps  # what it was doing before a crash
```

To build the installer, zip `jnr_solid_doctor.rb` and the `jnr_solid_doctor`
folder together and rename the file to `.rbz`.

## Credits

Ideas for the clean-up checks follow ThomThom's CleanUp (MIT).

## License

Apache License 2.0. See [LICENSE](LICENSE).
