# fluid2D-GPU

This iOS experiment implements GPU-based fluid simulations with Metal and MetalKit. The original UIKit/OpenGL implementation remains in the repository for reference.

## OceanBottle

The **OceanBottle** iPhone app uses a 2D Stable Fluids solver, an advected and reinitialized level set, volume correction, and spray/bubble particles to animate water in a bottle. Tilt input changes the effective gravity. It is a stylized 2D cross-section rather than a full 3D simulation.

Select the **OceanBottle** scheme in Xcode and run it on an iPhone (iOS 17 or later). Select a development team and a unique bundle identifier for device signing. The simulator displays a level waterline when motion data is unavailable; use a physical iPhone to try tilt interaction.

## OceanBottle3D iOS

The separate **OceanBottle3D iOS** target replaces the template renderer with a 3D, GPU-based free-surface solver. It uses a 40×40×40 staggered velocity grid, semi-Lagrangian velocity and level-set advection, iterative pressure projection with an air-side zero-pressure boundary, and level-set reinitialization. GPU-managed positive and negative marker particles are advected near the interface and used for particle-level-set corrections; a grid-count correction limits volume drift. A horizontal rectangular volume constrains the liquid, and a Metal ray marcher renders the implicit water surface and glass highlights. Core Motion supplies the changing gravity direction.

This is an original, simplified Foster–Fedkiw-inspired implementation, not a verbatim reproduction of “Practical Animation of Liquids.” It simplifies particle reseeding, grid resolution, boundary treatment, and rendering, and the rectangular volume uses a stylized optical model. The simulator can verify rendering, but tilt interaction requires a physical device.

Select the **OceanBottle3D iOS** scheme to build and run the new target on iPhone or iPad (iOS 17 or later). The app requests an orientation lock after entering landscape, with gravity mapped to the screen and the light above the water. iPadOS may allow rotation when the app is in a resizable window. Use the speed slider to slow the simulation to one-third of its normal speed and the transparency slider to adjust the water's appearance. The container adapts to the window's aspect ratio and starts expanded with its far wall matching the screen, without glass or reflection highlights; the upper-left zoom button switches between the fitted glass box and the expanded view. Tap the simulation to hide or show the controls and titles, including the zoom button. The optional live background is off by default; enabling it uses the rear camera with permission. The water refracts an approximation of the image on a plane behind the container, or on its far wall in expanded view. If the camera is unavailable or access is denied, the app uses a simulated background and makes the water more visible. Configure a development team and a unique bundle identifier before device signing.

## References

* [GPU Gems, Chapter 38. “Fast Fluid Dynamics Simulation on the GPU”](https://developer.nvidia.com/gpugems/GPUGems/gpugems_ch38.html)
* [GPU Gems 3, Chapter 30. “Real-Time Simulation and Rendering of 3D Fluids”](https://developer.nvidia.com/gpugems/GPUGems3/gpugems3_ch30.html)
* [Foster, N., and R. Fedkiw. 2001. “Practical Animation of Liquids.” SIGGRAPH 2001.](https://doi.org/10.1145/383259.383261)
* [Nguyen, D., R. Fedkiw, and H. W. Jensen. 2002. “Physically Based Modeling and Animation of Fire.” ACM Transactions on Graphics 21(3).](http://dl.acm.org/citation.cfm?id=566643)
* [Jos Stam. 1999. “Real-Time Fluid Dynamics for Games.”](http://www.intpowertechcorp.com/GDC03.pdf)
