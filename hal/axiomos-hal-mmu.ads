with AxiomOS.Types; use AxiomOS.Types;
with AxiomOS.Memory.Physical;
with AxiomOS.Memory.Virtual;
with AxiomOS.Boot.Protocol;
package AxiomOS.HAL.MMU is
   Kernel_Identity_Limit : constant := 2 ** 32;
   Identity_Block : constant := 2 ** 21;
   Owner_Identity_Hole : constant := 6 * Identity_Block;
   -- On failure Create releases partial tables and returns Root = 0.
   procedure Create (Pages : in out Memory.Physical.Allocator;
                     Info : Boot.Protocol.Boot_Info; Root : out U64;
                     Result : out Status; Identity_Hole : U64 := 0);
   procedure Map_Page (Pages : in out Memory.Physical.Allocator;
                       Root, Virtual_Base, Physical_Base : U64;
                       Rights : Memory.Virtual.Permissions; Result : out Status);
   -- Query includes supervisor identity blocks. Mutation below is restricted
   -- to 4 KiB user leaves; callers serialize mutation and must ensure
   -- the root is not active on another CPU. Destroy requires an inactive root.
   procedure Query_Page (Root, Virtual_Base : U64; Physical_Base : out U64;
                         Rights : out Memory.Virtual.Permissions; Result : out Status);
   procedure Unmap_Page (Pages : in out Memory.Physical.Allocator;
                         Root, Virtual_Base : U64; Result : out Status);
   procedure Protect_Page (Pages : in out Memory.Physical.Allocator;
                           Root, Virtual_Base : U64;
                           Rights : Memory.Virtual.Permissions; Result : out Status);
   procedure Activate (Root : U64);
   procedure Destroy (Pages : in out Memory.Physical.Allocator; Root : U64);
end AxiomOS.HAL.MMU;
