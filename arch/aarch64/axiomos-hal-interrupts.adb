with AxiomOS.HAL.Console;
with AxiomOS.HAL.Context;
with AxiomOS.HAL.CPU;
with AxiomOS.HAL.Timer;
with AxiomOS.Raw;
with AxiomOS.SMP;
package body AxiomOS.HAL.Interrupts is
   use type U32, U64;
   Distributor : constant U64 := 16#0800_0000#;
   CPU_Interface : constant U64 := 16#0801_0000#;
   MSI_Frame : constant U64 := 16#0802_0000#;
   Virtual_Timer : constant U32 := 27;
   Shootdown_SGI : constant U32 := 1;
   Targets : array (SMP.CPU_Index) of U32 with Atomic_Components;
   Block_SPI : U32;
   Destination : U64;
   function Block_Handler return U64
     with Import, Convention => C, External_Name => "axiom_pci_queue_irq";
   procedure Wait_Window
     with Import, Convention => C, External_Name => "axiom_block_wait_window";
   procedure Initialize_Shootdown (CPU, Hardware_Id : U64; Result : out Status) is
      pragma Unreferenced (Hardware_Id);
      Target : constant U32 := U32 (Raw.Load8 (Distributor + 16#800#));
   begin
      Result := Unsupported;
      if Target = 0 or else (Target and (Target - 1)) /= 0 then return; end if;
      Raw.Store8 (Distributor + 16#400# + U64 (Shootdown_SGI), 16#80#);
      Raw.Store32 (Distributor + 16#100#, 2 ** Natural (Shootdown_SGI));
      Targets (SMP.CPU_Index (CPU)) := Target;
      Result := Success;
   end Initialize_Shootdown;
   function Send_Shootdown (CPU, Hardware_Id : U64) return Boolean is
      pragma Unreferenced (Hardware_Id);
      Target : constant U32 := Targets (SMP.CPU_Index (CPU));
   begin
      if Target = 0 then return False; end if;
      Raw.Store32 (Distributor + 16#F00#, Target * 2 ** 16 or Shootdown_SGI);
      return True;
   end Send_Shootdown;
   function First_SPI return U32 is (Raw.Load32 (MSI_Frame + 8) / 2 ** 16 and 16#3FF#);
   function Block_Supported return Boolean is
     (First_SPI in 32 .. 1019 and then (Raw.Load32 (MSI_Frame + 8) and 16#3FF#) /= 0);
   function Block_Uses_Line return Boolean is (False);
   procedure Block_Connect_Line (Config, Hardware_Id : U64; Result : out Status) is
      pragma Unreferenced (Config, Hardware_Id);
   begin
      Result := Unsupported;
   end Block_Connect_Line;
   function Block_Controller_Address return U64 is (MSI_Frame);
   function Block_Is_Destination return Boolean is (HAL.Context.CPU_Index = Destination);
   procedure Block_Message (Address : out U64; Data : out U32) is
      ID : constant U32 := First_SPI;
      Register_Index : constant U64 := U64 (ID / 32) * 4;
      Configuration : constant U64 := Distributor + 16#C00# + U64 (ID / 16) * 4;
      Edge : constant U32 := 2 ** (Natural (ID mod 16) * 2 + 1);
      Mask : constant U32 := 2 ** Natural (ID mod 32);
   begin
      Destination := HAL.Context.CPU_Index;
      Block_SPI := ID;
      Raw.Store32 (Distributor + 16#180# + Register_Index, Mask);
      Raw.Store32 (Distributor + 16#280# + Register_Index, Mask);
      Raw.Store32 (Configuration, Raw.Load32 (Configuration) or Edge);
      Raw.Store8 (Distributor + 16#400# + U64 (ID), 16#80#);
      Raw.Store8 (Distributor + 16#800# + U64 (ID), Raw.Load8 (Distributor + 16#800#));
      CPU.Fence;
      Raw.Store32 (Distributor + 16#100# + Register_Index, Mask);
      Address := MSI_Frame + 16#40#;
      Data := ID;
   end Block_Message;
   procedure Block_Acknowledge is null;
   procedure Block_Wait_Window is
   begin
      Wait_Window;
   end Block_Wait_Window;

   function Dispatch (From_User : U64) return U64
     with Export, Convention => C, External_Name => "axiom_aarch64_irq";
   function Dispatch (From_User : U64) return U64 is
      Claim : constant U32 := Raw.Load32 (CPU_Interface + 16#C#);
      ID : constant U32 := Claim and 16#3FF#;
      Wake : U64 := 0;
   begin
      if ID >= 1020 then return 0;
      elsif ID = Virtual_Timer then Timer.Stop;
      elsif ID = Shootdown_SGI then null;
      elsif Block_SPI /= 0 and then ID = Block_SPI then Wake := Block_Handler;
      else Console.Panic ("unexpected GIC IRQ");
      end if;
      CPU.Fence;
      Raw.Store32 (CPU_Interface + 16#10#, Claim);
      if ID = Shootdown_SGI and then From_User /= 0 then return 2; end if;
      if Wake /= 0 and then From_User /= 0 then return 3; end if;
      if ID = Virtual_Timer then return 1; end if;
      return 0;
   end Dispatch;
end AxiomOS.HAL.Interrupts;
