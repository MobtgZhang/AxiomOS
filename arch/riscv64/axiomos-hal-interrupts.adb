with AxiomOS.HAL.Context;
with AxiomOS.HAL.CPU;
with AxiomOS.Raw;
package body AxiomOS.HAL.Interrupts is
   use type U8, U32, U64;
   PLIC : constant U64 := 16#0C00_0000#;
   ECAM : constant U64 := 16#3000_0000#;
   Claim, Destination : U64;
   Lines : U32;
   procedure Enable_External
     with Import, Convention => C, External_Name => "axiom_plic_enable_external";
   procedure Wait_Window
     with Import, Convention => C, External_Name => "axiom_block_wait_window";
   function Block_Handler return U64
     with Import, Convention => C, External_Name => "axiom_pci_queue_irq";
   procedure Enable_Software
     with Import, Convention => C, External_Name => "axiom_enable_software_irq";
   function SBI_Send_IPI (Hardware_Id : U64) return U64
     with Import, Convention => C, External_Name => "axiom_sbi_send_ipi";
   procedure Initialize_Shootdown (CPU, Hardware_Id : U64; Result : out Status) is
      pragma Unreferenced (CPU, Hardware_Id);
   begin
      Enable_Software;
      Result := Success;
   end Initialize_Shootdown;
   function Send_Shootdown (CPU, Hardware_Id : U64) return Boolean is
      pragma Unreferenced (CPU);
   begin
      return SBI_Send_IPI (Hardware_Id) = 0;
   end Send_Shootdown;
   function Block_Supported return Boolean is (True);
   function Block_Uses_Line return Boolean is (True);
   function Block_Controller_Address return U64 is (PLIC);
   function Block_Is_Destination return Boolean is (HAL.Context.CPU_Index = Destination);
   procedure Block_Connect_Line (Config, Hardware_Id : U64; Result : out Status) is
      Pin : constant U8 := Raw.Load8 (Config + 16#3D#);
      Context, Enables, Claim_Address : U64;
      Line : U32;
   begin
      Result := Unsupported;
      if Config not in ECAM .. ECAM + 2 ** 20 - 1 or else Pin not in 1 .. 4 or else
        Hardware_Id >= 64 then return; end if;
      Context := Hardware_Id * 2 + 1;
      Enables := PLIC + 16#2000# + Context * 16#80#;
      Claim_Address := PLIC + 16#20_0004# + Context * 4096;
      if Claim /= 0 and then Claim /= Claim_Address then return; end if;
      Line := 32 + U32 (((Config - ECAM) / 32768 + U64 (Pin) - 1) mod 4);
      Destination := HAL.Context.CPU_Index;
      if Claim = 0 then
         Claim := Claim_Address;
         for Word in U64 range 0 .. 3 loop
            Raw.Store32 (Enables + Word * 4, 0);
         end loop;
      end if;
      Raw.Store32 (PLIC + U64 (Line) * 4, 1);
      Raw.Store32 (Claim - 4, 0);
      Lines := Lines or 2 ** Natural (Line - 32);
      Raw.Store32 (Enables + 4, Lines);
      CPU.Fence;
      Enable_External;
      Result := Success;
   end Block_Connect_Line;
   procedure Block_Message (Address : out U64; Data : out U32) is
   begin
      Address := 0; Data := 0;
   end Block_Message;
   procedure Block_Acknowledge is null;
   procedure Block_Wait_Window is
   begin
      Wait_Window;
   end Block_Wait_Window;
   function Dispatch return U64 with Export, Convention => C, External_Name => "axiom_riscv_block_irq";
   function Dispatch return U64 is
      ID : constant U32 := Raw.Load32 (Claim);
      Wake : U64 := 0;
   begin
      if ID = 0 then return 0; end if;
      if ID in 32 .. 35 and then (Lines and 2 ** Natural (ID - 32)) /= 0 then Wake := Block_Handler; end if;
      CPU.Fence;
      Raw.Store32 (Claim, ID);
      return Wake;
   end Dispatch;
end AxiomOS.HAL.Interrupts;
