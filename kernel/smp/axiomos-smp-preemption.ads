with AxiomOS.Types; use AxiomOS.Types;
package AxiomOS.SMP.Preemption with Preelaborate is
   procedure Protect_Spin (Saved : in out U64);
   procedure Unprotect_Spin (Saved : U64);
   function Spin_Protected return Boolean;
end AxiomOS.SMP.Preemption;
