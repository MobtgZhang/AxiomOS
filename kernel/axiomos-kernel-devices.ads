with AxiomOS.Boot.Protocol;
with AxiomOS.Types; use AxiomOS.Types;
package AxiomOS.Kernel.Devices is
   procedure Initialize (Info : Boot.Protocol.Boot_Info; Result : out Status);
   procedure Check_Concurrent (Result : out Status);
   procedure Check_Interrupt_Read (Result : out Status);
   procedure Prepare_Entropy (Result : out Status);
   procedure Check_Entropy_Interrupts (Result : out Status);
   function Entropy_Config_Address return U64;
end AxiomOS.Kernel.Devices;
