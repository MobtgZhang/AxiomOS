with AxiomOS.Memory.Physical;
with AxiomOS.Types; use AxiomOS.Types;
package AxiomOS.Kernel.Views is
   type CPU_View is limited private;
   procedure Create (State : in out CPU_View; Pages : in out Memory.Physical.Allocator;
                     Template, Virtual_Base, Physical_Base, Length : U64;
                     Second_Offset, Second_Length : U64;
                     Transport_VA, Transport_PA, Transport_Length : U64; Result : out Status);
   function Idle_Root (State : CPU_View) return U64;
   function Bind (State : CPU_View; Process_Root : U64) return U64;
private
   type CPU_View is limited record
      Kernel_Root, Dispatch_Root, Owner_Entry : U64 := 0;
   end record;
end AxiomOS.Kernel.Views;
