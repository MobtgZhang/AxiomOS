with AxiomOS.HAL.CPU;
package body AxiomOS.SMP.Preemption is
   use type U64;
   Protected_CPU : array (CPU_Index) of Boolean := (others => False) with Volatile_Components;
   function Current return CPU_Index is (CPU_Index (HAL.CPU.Local_Index));

   procedure Protect_Spin (Saved : in out U64) is
   begin
      HAL.CPU.Mask_Interrupts (Saved);
      if Saved /= 0 then Protected_CPU (Current) := True; end if;
   end Protect_Spin;

   procedure Unprotect_Spin (Saved : U64) is
   begin
      if Saved /= 0 then Protected_CPU (Current) := False; end if;
      HAL.CPU.Restore_Interrupts (Saved);
   end Unprotect_Spin;

   function Spin_Protected return Boolean is (Protected_CPU (Current));
end AxiomOS.SMP.Preemption;
