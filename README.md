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
- **Join into One Solid** does the same for separate objects: select two or more
  solids and press the button.
- **Check Whole Model** finds every object that needs repair.
- **Clean Model** removes leftover lines and faces.
- **Update from File...** installs a newer `.rbz` that you downloaded. It checks that the
  file is a complete Solid Doctor package before anything is changed.
- **About Solid Doctor** shows the version and author. They are also at the bottom
  of the panel.

### The toolbar

Check Selection, Check Whole Model, Join into One Solid and Clean Model each have a
button. If you don't see them, turn on **View > Toolbars > Solid Doctor**. You can also
give each one a keyboard shortcut in SketchUp's preferences.

### The panel

Each problem gets its own color, a plain explanation and a fix. The panel is shown
here with sample problems.

<img src="docs/images/panel.png" width="380" alt="The Solid Doctor panel listing a stray face and a hole, with Fix buttons">

### Joining shapes

![Two overlapping spheres: before, with the crossing found, and joined into one solid](docs/images/joining.png)

## Install

1. Download `dist/jnr_solid_doctor_1.4.7.rbz`.
2. In SketchUp, open **Extension Manager > Install Extension** and choose the file.
3. Restart SketchUp and open **Extensions > Solid Doctor**.

From version 1.4.6 on, you can update with **Extensions > Solid Doctor > Update from
File...** and a restart.

The extension is not signed. If it does not load, change the loading policy with
the gear icon in Extension Manager. Install it separately in each SketchUp version.

Needs SketchUp 2017 or newer.

## Good to know

- Before a big repair, unsaved work is copied to your temp folder. If SketchUp crashes,
  Solid Doctor tells you where that copy is the next time you open it. Copies are
  removed after 7 days, so still save your model yourself.
- Undo asks first when the last change was not made by Solid Doctor.
- Joining uses Union in SketchUp Pro and Outer Shell otherwise. Hollows are
  kept, but joining into a hollow needs Pro.
- Components stay components. Joining the parts inside one keeps its name, and all its
  copies stay linked. When you join several objects and one is a component, you are asked
  what to name the result. If that name is still in use, it gets a number.
- Joining only groups gives a new group.
- The repair tools were stress tested in SketchUp Pro 2020 and SketchUp 2027. The code also
  passes on Ruby 2.2, which the oldest supported versions use.
- A shape buried inside another, or parts that touch at one corner only, are pointed
  out but never changed without asking.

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
